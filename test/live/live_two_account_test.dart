// StreamAudioResponse is experimental in just_audio 0.10, like the sources.
// ignore_for_file: experimental_member_use

import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/audio_player/cloud_stream_audio_source.dart';
import 'package:owlsonic/core/services/audio_player/shared_stream_source_factory.dart';
import 'package:owlsonic/core/services/ingestion/audio_ingestion_worker.dart';
import 'package:owlsonic/core/services/ingestion/file_digest_service.dart';
import 'package:owlsonic/core/services/ingestion/ingestion_policy.dart';
import 'package:owlsonic/core/services/playback/owlsonic_shared_gateway.dart';
import 'package:owlsonic/core/services/playback/shared_source_resolver.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/ingestion/audio_ingestion_job_store.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic_track_upload_repository.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_upload.dart';
import 'package:owlsonic/layers/domain/entities/ingestion/audio_ingestion_job.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/layers/domain/entities/playable_ref.dart';
import 'package:drift/drift.dart' show Value;
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

import 'live_env.dart';

/// Account A contributes a controlled file; the backend validates and stages
/// it; an operator verifies the link (development only); account B resolves
/// and streams it; the operator revokes it.
///
/// VERIFIED_REAL_HTTP: real FastAPI, real PostgreSQL, real MinIO, real FFmpeg,
/// driven through the Flutter repositories, ingestion worker and stream source.
/// This is NOT decoded-audio playback: see integration_test/ for that.
void main() {
  final env = LiveEnv.tryLoad();
  final skip = env == null ? LiveEnv.skipReason : null;

  late LiveClient a;
  late LiveClient b;
  late OwlSonic2Api apiA;
  late OwlSonic2Api apiB;
  late Directory dir;
  late AppDatabase db;
  late AudioIngestionJobStore store;
  late AudioIngestionWorker worker;
  late AccountScope scopeA;
  final tag = DateTime.now().microsecondsSinceEpoch.toString();
  late String providerTrackId;
  String? assetId;
  String? privateTrackId;

  setUpAll(() async {
    if (env == null) return;
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
    providerTrackId = 'live-$tag';
    dir = await Directory.systemTemp.createTemp('owl_live_');
    final path = '${dir.path}/song.mp3';
    final ff = await Process.run('ffmpeg', [
      '-v',
      'error',
      '-y',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=${300 + int.parse(tag.substring(tag.length - 3))}:duration=3',
      '-metadata',
      'title=LIVE-A',
      path,
    ]);
    expect(
      ff.exitCode,
      0,
      reason: 'ffmpeg is needed for the controlled fixture',
    );

    a = env.newClient(installation: 'live-install-a-$tag');
    b = env.newClient(installation: 'live-install-b-$tag');
    await a.createAccountAndLogin('flutter-a');
    await b.createAccountAndLogin('flutter-b');
    apiA = OwlSonic2Api(a.client);
    apiB = OwlSonic2Api(b.client);

    db = AppDatabase(NativeDatabase.memory());
    store = AudioIngestionJobStore(db);
    scopeA = AccountScope()..change('account-a');
    worker = AudioIngestionWorker(
      store: store,
      api: apiA,
      digests: FileDigestService(appDir: dir.path),
      scope: scopeA,
      settings: IngestionPolicySettings.new,
      conditions: () async =>
          const DeviceConditions(network: NetworkKind.unmetered),
      cellular: CellularUsageLedger(preferences: SharedPreferencesAsync()),
      ingestionEnabled: () => true,
      pollDelay: const Duration(seconds: 1),
    );
  });

  tearDownAll(() async {
    if (env == null) return;
    await db.close();
    await dir.delete(recursive: true);
    SharedPreferencesAsyncPlatform.instance = null;
  });

  test(
    '1. without consent the backend refuses a contribution (403 SHARING_CONSENT_REQUIRED)',
    () async {
      final claim = IngestionClaim(
        provider: 'fixture',
        providerTrackId: providerTrackId,
      );
      await expectLater(
        apiA.createIngestion(
          idempotencyKey: 'live-key-noconsent-$tag',
          sourceSha256: 'a' * 64,
          sizeBytes: 100,
          claim: claim,
        ),
        throwsA(
          predicate((e) => e.toString().contains('SHARING_CONSENT_REQUIRED')),
        ),
      );
    },
    skip: skip,
  );

  test(
    '2. A opts in once (account-wide) and the Flutter worker contributes the file',
    () async {
      final s = await apiA.sharing();
      await apiA.setSharing(
        contribute: true,
        consentVersion: s.currentConsentVersion,
      );

      await db
          .into(db.trackTable)
          .insert(
            TrackTableCompanion.insert(
              id: 'track-a',
              title: 'Live',
              sourceType: 'youtube',
              sourceUri: 'x',
              pathToFile: const Value('song.mp3'),
            ),
          );
      final job = await store.enqueue(
        ownerKey: 'account-a',
        trackId: 'track-a',
        filePath: 'song.mp3',
        consentGiven: true,
        claimProvider: 'fixture',
        claimProviderTrackId: providerTrackId,
      );

      final deadline = DateTime.now().add(const Duration(seconds: 90));
      AudioIngestionJob? current;
      while (DateTime.now().isBefore(deadline)) {
        await worker.runOnce();
        current = await store.get(job.id);
        if (current!.state.isTerminal) break;
        await Future<void>.delayed(const Duration(milliseconds: 700));
      }
      expect(
        current!.state,
        AudioIngestionState.done,
        reason: current.lastErrorCode ?? '',
      );

      final sessions = await apiA.ingestions();
      final mine = sessions.items.firstWhere(
        (s) => s.claim.providerTrackId == providerTrackId,
      );
      expect(mine.state, IngestionServerState.finalized);
      expect(mine.assetId, isNotNull);
      expect(mine.sourceSha256, current.sourceSha256);
      assetId = mine.assetId;
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    '3. finalized is only a candidate: B cannot resolve it (by asset id or by provider)',
    () async {
      expect(
        await apiB.resolveAsset(assetId!),
        const ResolveNotFound(NotFoundReason.noAsset),
      );
      expect(
        await apiB.resolve(
          provider: 'fixture',
          providerTrackId: providerTrackId,
        ),
        const ResolveNotFound(NotFoundReason.noAsset),
      );
      // Not even the contributor is served an unverified asset.
      expect(
        await apiA.resolveAsset(assetId!),
        const ResolveNotFound(NotFoundReason.noAsset),
      );
    },
    skip: skip,
  );

  test(
    '4. the development operator verifies the link (fixture basis); B resolves both ways',
    () async {
      final link = await env!.operator('link-id', [assetId!]);
      await env.operator('seed-catalog', [
        providerTrackId,
        'Live Fixture Song',
      ]);
      final verified = await env.operator('verify-link', [
        link['link_id'] as String,
      ]);
      expect(verified['changed'], isTrue);

      final byAsset = await apiB.resolveAsset(
        assetId!,
        supportedContainers: const ['mp3', 'm4a'],
      );
      final byProvider = await apiB.resolve(
        provider: 'fixture',
        providerTrackId: providerTrackId,
      );
      final hitA = byAsset as ResolveAvailable;
      final hitP = byProvider as ResolveAvailable;
      expect(hitA.assetId, assetId);
      expect(hitP.assetId, assetId);
      expect(hitA.stream.mimeType, startsWith('audio/'));
      expect(hitA.stream.contentLength, greaterThan(1000));
      expect(hitA.stream.url.host, Uri.parse(env.storageEndpoint).host);
      expect(
        hitA.stream.url.port,
        Uri.parse(env.storageEndpoint).port,
        reason:
            'the signed URL names the storage endpoint; its host is never rewritten',
      );
    },
    skip: skip,
  );

  test(
    '5. B streams the asset from real storage: full read, Range slice, seek',
    () async {
      final gateway = OwlSonicSharedGateway(apiB);
      final resolver = SharedSourceResolver(gateway: gateway)
        ..setOwner('account-b');
      final source =
          buildSharedStreamSource(
                SharedAssetRef(assetId!),
                ResolverSharedStreamLocator(resolver),
              )
              as SharedStreamAudioSource;

      Future<Uint8List> read(int? s, int? e) async {
        final response = await source.request(s, e);
        final out = BytesBuilder();
        await for (final c in response.stream) {
          out.add(c);
        }
        return out.toBytes();
      }

      final full = await read(null, null);
      final resolved = (await apiB.resolveAsset(assetId!)) as ResolveAvailable;
      expect(full.length, resolved.stream.contentLength);
      final slice = await read(1000, 1500);
      expect(slice, full.sublist(1000, 1500));
      final mid = full.length ~/ 2;
      expect(await read(mid, mid + 400), full.sublist(mid, mid + 400));
      // MP3 frames start with an 0xFF sync byte or an ID3 header.
      expect(full[0] == 0xFF || (full[0] == 0x49 && full[1] == 0x44), isTrue);
    },
    skip: skip,
  );

  test(
    '6. a rejected (expired/forged) signed URL is renewed through a fresh resolve, once',
    () async {
      final good = (await apiB.resolveAsset(assetId!)) as ResolveAvailable;
      final forged = good.stream.url.replace(
        queryParameters: {
          ...good.stream.url.queryParameters,
          'X-Amz-Signature': '0' * 64,
        },
      );
      var calls = 0;
      final gateway = _CountingGateway(
        OwlSonicSharedGateway(apiB),
        (real) => calls++ == 0
            ? SharedStream(
                uri: forged,
                expiresAt: DateTime.now().add(const Duration(minutes: 10)),
              )
            : real,
      );
      final resolver = SharedSourceResolver(gateway: gateway)
        ..setOwner('account-b');
      final source =
          buildSharedStreamSource(
                SharedAssetRef(assetId!),
                ResolverSharedStreamLocator(resolver),
              )
              as SharedStreamAudioSource;

      final response = await source.request(0, 600);
      final out = BytesBuilder();
      await for (final c in response.stream) {
        out.add(c);
      }
      expect(out.length, 600);
      expect(
        calls,
        2,
        reason: 'the forged URL was refused by storage (403), one renewal',
      );
    },
    skip: skip,
  );

  test(
    '7. A\'s private Cloud audio is never served through shared resolution',
    () async {
      // A private Cloud upload through the Flutter upload repository.
      final id = '018f2c3a-0000-7000-8000-${tag.substring(tag.length - 12)}';
      final path = '${dir.path}/private.mp3';
      final ff = await Process.run('ffmpeg', [
        '-v',
        'error',
        '-y',
        '-f',
        'lavfi',
        '-i',
        'sine=frequency=${1300 + int.parse(tag.substring(tag.length - 3))}:duration=2',
        path,
      ]);
      expect(ff.exitCode, 0);
      final uploaded = await OwlSonicTrackUploadRepository(a.client).upload(
        CloudUploadRequest(
          localId: 'live-private',
          audioPath: path,
          manifest: TrackManifest(trackId: id, title: 'Private $tag'),
          idempotencyKey: 'live-private-$tag-0000',
        ),
      );
      privateTrackId = uploaded.id;
      expect(privateTrackId, id);
      for (final api in [apiA, apiB]) {
        expect(
          await api.resolveAsset(privateTrackId!),
          const ResolveNotFound(NotFoundReason.noAsset),
        );
      }
    },
    skip: skip,
  );

  test('8. revocation: new resolves stop for B', () async {
    final revoked = await env!.operator('revoke-asset', [assetId!]);
    expect(revoked['changed'], isTrue);
    expect(
      await apiB.resolveAsset(assetId!),
      const ResolveNotFound(NotFoundReason.noAsset),
    );
    expect(
      await apiB.resolve(provider: 'fixture', providerTrackId: providerTrackId),
      const ResolveNotFound(NotFoundReason.noAsset),
    );
  }, skip: skip);
}

class _CountingGateway implements SharedAvailabilityGateway {
  _CountingGateway(this._real, this._tweak);
  final OwlSonicSharedGateway _real;
  final SharedStream Function(SharedStream real) _tweak;
  @override
  Future<SharedStream?> resolve(ProviderRef ref) async {
    final real = await _real.resolve(ref);
    return real == null ? null : _tweak(real);
  }
}
