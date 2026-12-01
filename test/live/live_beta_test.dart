// StreamAudioResponse is experimental in just_audio 0.10.
// ignore_for_file: experimental_member_use

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/network/owlsonic/client_capabilities.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/core/services/audio_player/cloud_stream_audio_source.dart';
import 'package:owlsonic/core/services/audio_player/shared_stream_source_factory.dart';
import 'package:owlsonic/core/services/playback/owlsonic_shared_gateway.dart';
import 'package:owlsonic/core/services/playback/shared_source_resolver.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic_cloud_repositories.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/layers/domain/entities/playable_ref.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:uuid/uuid.dart';

import 'live_env.dart';

class _CountingGateway implements SharedAvailabilityGateway {
  _CountingGateway(this.inner);
  final SharedAvailabilityGateway inner;
  int calls = 0;
  @override
  Future<SharedStream?> resolve(ProviderRef ref) {
    calls++;
    return inner.resolve(ref);
  }
}

/// Beta contract (ede7ca4c / e192c6c7) over real HTTP: save of a shared asset,
/// More like this, publication status, and REAL signed-URL expiry.
///
/// The expiry test needs the backend started with
/// `DEV_SHARED_STREAM_URL_TTL_SECONDS` (1..59, development only); it reads the
/// effective TTL from `expires_in` and skips with a reason when it is the
/// production default.
void main() {
  final env = LiveEnv.tryLoad();
  final skip = env == null ? LiveEnv.skipReason : null;
  final tag = DateTime.now().microsecondsSinceEpoch.toString();
  final base = 400 + int.parse(tag.substring(tag.length - 3));

  late Directory dir;
  late LiveClient a;
  late LiveDevice b;
  late OwlSonic2Api apiA;
  late ({String assetId, String ingestionId, String providerTrackId}) one;
  late ({String assetId, String ingestionId, String providerTrackId}) two;
  late ({String assetId, String ingestionId, String providerTrackId}) three;
  late ({String assetId, String ingestionId, String providerTrackId}) bare;

  setUpAll(() async {
    if (env == null) return;
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
    dir = await Directory.systemTemp.createTemp('owl_live_beta_');
    a = env.newClient(installation: 'live-beta-a-$tag');
    await a.createAccountAndLogin('beta-a');
    apiA = OwlSonic2Api(a.client);
    b = await LiveDevice.newAccount(env, 'beta-b', capable: true);

    one = await contributeSharedSong(
      env,
      a,
      dir,
      tag: '1$tag',
      frequency: base,
    );
    two = await contributeSharedSong(
      env,
      a,
      dir,
      tag: '2$tag',
      frequency: base + 40,
    );
    three = await contributeSharedSong(
      env,
      a,
      dir,
      tag: '3$tag',
      frequency: base + 80,
    );
    bare = await contributeSharedSong(
      env,
      a,
      dir,
      tag: '4$tag',
      frequency: base + 120,
    );
  });

  tearDownAll(() async {
    if (env == null) return;
    await b.close();
    await dir.delete(recursive: true);
  });

  test(
    '1. publication_status follows the real lifecycle, apart from the upload state',
    () async {
      // Finalized by the worker, nobody verified it yet.
      final before = await apiA.ingestion(one.ingestionId);
      expect(before.state, IngestionServerState.finalized);
      expect(
        before.publicationStatus,
        PublicationStatus.awaitingVerification,
        reason: 'finalized is not published',
      );

      await verifySharedSong(
        env!,
        one.assetId,
        one.providerTrackId,
        catalogTitle: 'Beta One $tag',
      );
      final verified = await apiA.ingestion(one.ingestionId);
      expect(verified.publicationStatus, PublicationStatus.verifiedSharedReady);

      // The listing carries the same field.
      final listed = (await apiA.ingestions()).items.firstWhere(
        (i) => i.id == one.ingestionId,
      );
      expect(listed.publicationStatus, PublicationStatus.verifiedSharedReady);

      // Revocation (separate throwaway asset so the others stay playable).
      final doomed = await contributeSharedSong(
        env,
        a,
        dir,
        tag: '9$tag',
        frequency: base + 200,
      );
      await verifySharedSong(env, doomed.assetId, doomed.providerTrackId);
      await env.operator('revoke-asset', [doomed.assetId]);
      final revoked = await apiA.ingestion(doomed.ingestionId);
      expect(revoked.publicationStatus, PublicationStatus.revoked);

      // A fresh session that never finalized is not submitted.
      final created = await apiA.createIngestion(
        idempotencyKey: 'beta-key-$tag',
        sourceSha256: 'b' * 64,
        sizeBytes: 100,
        claim: IngestionClaim(
          provider: 'fixture',
          providerTrackId: 'never-$tag',
        ),
      );
      expect(created.publicationStatus, PublicationStatus.notSubmitted);
      await apiA.cancelIngestion(created.id);
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    '2. save a shared asset: 201 then 200 idempotent, favorite kept, synced, usable in a playlist',
    () async {
      await verifySharedSong(
        env!,
        two.assetId,
        two.providerTrackId,
        catalogTitle: 'Beta Two $tag',
      );
      await verifySharedSong(
        env,
        three.assetId,
        three.providerTrackId,
        catalogTitle: 'Beta Three $tag',
      );

      final first = await b.api.saveSharedAsset(two.assetId);
      expect(
        first.title,
        'Beta Two $tag',
        reason: 'metadata comes from trusted catalog data',
      );
      final fav = await b.api.setExternalFavorite(first.id, true);
      expect(fav.favorite, isTrue);
      final again = await b.api.saveSharedAsset(two.assetId);
      expect(again.id, first.id);
      expect(
        again.favorite,
        isTrue,
        reason: 'saving again keeps the favorite flag',
      );
      expect(
        (await b.api.externalItems()).items.where((i) => i.id == first.id),
        hasLength(1),
      );

      // Same-account sync: another device of B sees the saved item.
      final other = await LiveDevice.signIn(
        env,
        email: b.live.email!,
        installation: 'beta-b2-$tag',
        capable: true,
      );
      addTearDown(other.close);
      await other.sync();
      final rows = await other.db
          .select(other.db.externalLibraryItemTable)
          .get();
      expect(rows.map((r) => r.itemId), contains(first.id));

      // Mixed playlists keep working with it.
      const uuid = Uuid();
      final playlistId = uuid.v7();
      const caps = ClientCapabilities({'sync-ext.v1'});
      final playlists = OwlSonicPlaylistRepository(
        b.client,
        capabilities: () => caps,
      );
      await playlists.create(id: playlistId, name: 'Saved from shared $tag');
      await b.api.addExternalToPlaylist(
        playlistId,
        entryId: uuid.v7(),
        externalItemId: first.id,
        capabilities: caps,
      );
      expect((await b.api.playlistRefs(playlistId)).items, hasLength(1));

      // It no longer appears as an unsaved Wave candidate.
      final wave = await b.api.waveCandidates(kinds: {'shared'});
      expect(wave.items.map((c) => c.id), isNot(contains(two.assetId)));
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    '3. a playable asset can be unsaveable; unknown and unverified assets are 404; nothing is invented',
    () async {
      // Verified link WITHOUT a catalog track: it plays, but there is no trusted
      // metadata to save.
      await verifySharedSong(env!, bare.assetId, bare.providerTrackId);
      final plays = await b.api.resolveAsset(bare.assetId);
      expect(plays, isA<ResolveAvailable>(), reason: 'playable');
      Object? error;
      try {
        await b.api.saveSharedAsset(bare.assetId);
      } on OwlSonicApiException catch (e) {
        error = e;
      }
      // The server decides: either it saves from other trusted data, or answers
      // the single 404. Both are legal; fabricating is not.
      if (error != null) {
        final e = error as OwlSonicApiException;
        expect(e.statusCode, 404);
        expect(e.code, 'SHARED_ASSET_NOT_FOUND');
      }
      await expectLater(
        b.api.saveSharedAsset(const Uuid().v4()),
        throwsA(
          isA<OwlSonicApiException>().having(
            (e) => e.code,
            'code',
            'SHARED_ASSET_NOT_FOUND',
          ),
        ),
      );
    },
    skip: skip,
  );

  test(
    '4. More like this: seeded page ranks by similarity; unknown seed is 404; no error for an empty page',
    () async {
      // The analysis runner needs a moment after verification.
      WavePage? page;
      final deadline = DateTime.now().add(const Duration(seconds: 90));
      while (DateTime.now().isBefore(deadline)) {
        page = await b.api.waveCandidates(seedAssetId: three.assetId);
        if (page.seed?.status == WaveSeedStatus.ok && page.items.isNotEmpty)
          break;
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      expect(page!.seed?.assetId, three.assetId);
      expect(page.seed?.status, WaveSeedStatus.ok);
      expect(
        page.items,
        isNotEmpty,
        reason: 'other unsaved shared songs exist',
      );
      expect(page.items.every((c) => c.similarity != null), isTrue);
      expect(page.items.map((c) => c.id), isNot(contains(three.assetId)));
      for (final c in page.items) {
        expect(c.analysis.embedding.length, c.analysis.embeddingDimension);
      }
      final sims = [for (final c in page.items) c.similarity!];
      expect(
        [...sims]..sort((x, y) => y.compareTo(x)),
        sims,
        reason: 'best first',
      );

      await expectLater(
        b.api.waveCandidates(seedAssetId: const Uuid().v4()),
        throwsA(
          isA<OwlSonicApiException>().having(
            (e) => e.statusCode,
            'status',
            404,
          ),
        ),
      );
      // A cursor from an unseeded listing does not fit a seeded request.
      final plain = await b.api.waveCandidates(limit: 1);
      if (plain.nextCursor != null) {
        await expectLater(
          b.api.waveCandidates(
            seedAssetId: three.assetId,
            cursor: plain.nextCursor,
          ),
          throwsA(
            isA<OwlSonicApiException>().having(
              (e) => e.statusCode,
              'status',
              400,
            ),
          ),
        );
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    '5. REAL expiry: bytes, wait for the storage to refuse, resolve again, read and seek again',
    () async {
      final first =
          (await b.api.resolveAsset(three.assetId)) as ResolveAvailable;
      final ttl = first.stream.expiresIn;
      if (ttl > 59) {
        markTestSkipped(
          'backend runs the production TTL ($ttl s): start it with '
          'DEV_SHARED_STREAM_URL_TTL_SECONDS=15 (development only)',
        );
        return;
      }

      Future<(int, int)> get(Uri uri, String range) async {
        final client = HttpClient();
        try {
          final request = await client.getUrl(uri);
          request.headers.set('Range', range);
          final response = await request.close();
          final bytes = await response.fold<int>(0, (n, c) => n + c.length);
          return (response.statusCode, bytes);
        } finally {
          client.close(force: true);
        }
      }

      final (status0, n0) = await get(first.stream.url, 'bytes=0-499');
      expect([200, 206], contains(status0));
      expect(n0, greaterThan(0));

      // Through the real source, with a counting gateway: the first read caches
      // the URL, the read after expiry must resolve again by itself.
      final gateway = _CountingGateway(OwlSonicSharedGateway(b.api));
      final resolver = SharedSourceResolver(gateway: gateway)
        ..setOwner('beta-b');
      final source =
          buildSharedStreamSource(
                SharedAssetRef(three.assetId),
                ResolverSharedStreamLocator(resolver),
              )
              as SharedStreamAudioSource;
      Future<int> read(int start, int end) async {
        final response = await source.request(start, end);
        var n = 0;
        await for (final c in response.stream) {
          n += c.length;
        }
        return n;
      }

      expect(await read(0, 400), 400);
      expect(gateway.calls, 1);

      // Wait until storage refuses the OLD url (a real expiry, no forged signature).
      var refused = false;
      final wait = DateTime.now().add(Duration(seconds: ttl + 40));
      while (DateTime.now().isBefore(wait)) {
        final (status, _) = await get(first.stream.url, 'bytes=0-9');
        if (status == 403) {
          refused = true;
          break;
        }
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      expect(
        refused,
        isTrue,
        reason: 'storage must reject the expired URL with 403',
      );

      // A new resolve gives a different, valid URL.
      final second =
          (await b.api.resolveAsset(three.assetId)) as ResolveAvailable;
      expect(second.stream.url, isNot(first.stream.url));
      expect(
        second.stream.url.host,
        first.stream.url.host,
        reason: 'host never rewritten',
      );
      final (status2, n2) = await get(second.stream.url, 'bytes=0-499');
      expect([200, 206], contains(status2));
      expect(n2, greaterThan(0));

      // The playback source renews on its own and can seek after expiry.
      final total = second.stream.contentLength;
      final mid = total ~/ 2;
      final got = await read(mid, mid + 300);
      expect(got, 300);
      expect(
        gateway.calls,
        greaterThanOrEqualTo(2),
        reason: 'a fresh resolve after expiry',
      );
      final tail = await read(total - 200, total);
      expect(tail, greaterThan(0));
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
