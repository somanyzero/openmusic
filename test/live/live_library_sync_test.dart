import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/network/owlsonic/client_capabilities.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/repositories/external_library_repository.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic_cloud_repositories.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:uuid/uuid.dart';

import 'live_env.dart';

/// Unified Library and sync against the real backend.
///
/// "Devices" are independent Flutter client states (own tokens, installation id,
/// database, cursor). A1/A2/A3 are the SAME account (cross-device sync); B is a
/// DIFFERENT account (isolation). VERIFIED_REAL_HTTP.
void main() {
  final env = LiveEnv.tryLoad();
  final skip = env == null ? LiveEnv.skipReason : null;
  const uuid = Uuid();

  late LiveDevice a1; // capable, the device that edits
  late LiveDevice a2; // capable, second device of the same account
  late LiveDevice a3; // legacy view (no capability header)
  late LiveDevice b; // another account
  late ExternalLibraryRepository library;
  late OwlSonicPlaylistRepository playlistsCapable;
  late OwlSonicPlaylistRepository playlistsLegacy;
  late Directory dir;
  final tag = DateTime.now().microsecondsSinceEpoch.toString();
  late String externalId;
  late String playlistId;
  late String trackId;
  late List<String> entryIds;

  const capableHeader = ClientCapabilities({'sync-ext.v1'});

  setUpAll(() async {
    if (env == null) return;
    dir = await Directory.systemTemp.createTemp('owl_live_lib_');
    a1 = await LiveDevice.newAccount(env, 'lib-a1', capable: true);
    final email = a1.live.email!;
    a2 = await LiveDevice.signIn(
      env,
      email: email,
      installation: 'live-a2-$tag',
      capable: true,
    );
    a3 = await LiveDevice.signIn(
      env,
      email: email,
      installation: 'live-a3-$tag',
      capable: false,
    );
    b = await LiveDevice.newAccount(env, 'lib-b', capable: true);
    library = ExternalLibraryRepository(
      api: a1.api,
      store: a1.store,
      isEnabled: () => true,
      requestSync: () {},
      capabilities: () => capableHeader,
    );
    playlistsCapable = OwlSonicPlaylistRepository(
      a1.client,
      capabilities: () => capableHeader,
    );
    playlistsLegacy = OwlSonicPlaylistRepository(a1.client);
  });

  tearDownAll(() async {
    if (env == null) return;
    for (final d in [a1, a2, a3, b]) {
      await d.close();
    }
    await dir.delete(recursive: true);
  });

  Future<List<ExternalLibraryItemTableData>> rows(LiveDevice d) =>
      d.db.select(d.db.externalLibraryItemTable).get();

  test(
    '1. save without audio on device 1; device 2 bootstraps it; the legacy device sees nothing',
    () async {
      final saved = await library.save(
        provider: 'spotify',
        providerTrackId: 'live-sp-$tag',
        title: 'Live External',
        artistName: 'Live Artist',
        durationMs: 123000,
      );
      externalId = saved.id;
      expect(
        (await rows(a1)).single.itemId,
        externalId,
        reason: 'shown at once, before any sync',
      );

      await a2.sync();
      final onA2 = await rows(a2);
      expect(onA2.single.itemId, externalId);
      expect(onA2.single.title, 'Live External');
      expect(a2.view.read(), completion(contains('sync-ext.v1')));

      await a3.sync();
      expect(
        await rows(a3),
        isEmpty,
        reason: 'without the header the server sends no gated events',
      );
      expect(
        await a3.cursor.read(),
        isNotNull,
        reason: 'and the legacy sync itself works',
      );
    },
    skip: skip,
  );

  test(
    '2. saving the same song again is idempotent (same item, favorite kept)',
    () async {
      final again = await library.save(
        provider: 'spotify',
        providerTrackId: 'live-sp-$tag',
        title: 'Live External',
      );
      expect(again.id, externalId);
      expect(
        (await a1.api.externalItems()).items.where((i) => i.id == externalId),
        hasLength(1),
      );
    },
    skip: skip,
  );

  test(
    '3. like adds+favorites; unlike keeps the item; device 2 follows by delta',
    () async {
      await library.like(
        provider: 'spotify',
        providerTrackId: 'live-sp-$tag',
        title: 'Live External',
      );
      await a2.sync();
      expect((await rows(a2)).single.favorite, isTrue);

      await library.unlike(externalId);
      await a2.sync();
      final after = await rows(a2);
      expect(after.single.favorite, isFalse);
      expect(
        after,
        hasLength(1),
        reason: 'unlike does not remove it from the Library',
      );
    },
    skip: skip,
  );

  test(
    '4. a mixed playlist keeps order and duplicates; device 2 gets the same typed list',
    () async {
      trackId = await uploadPrivateTrack(
        a1.live,
        dir,
        'Live Cloud Track',
        frequency: 500 + (DateTime.now().millisecond % 300),
      );
      playlistId = uuid.v7();
      await playlistsCapable.create(id: playlistId, name: 'Live Mixed $tag');
      await playlistsCapable.addItem(
        playlistId,
        itemId: uuid.v7(),
        trackId: trackId,
      );
      await library.addToPlaylist(playlistId, externalId);
      await library.addToPlaylist(
        playlistId,
        externalId,
      ); // a duplicate is allowed
      await playlistsCapable.addItem(
        playlistId,
        itemId: uuid.v7(),
        trackId: trackId,
      ); // the track twice

      final refs = await a1.api.playlistRefs(playlistId);
      expect(refs.items.map((e) => e.position), [
        0,
        1,
        2,
        3,
      ], reason: 'dense from 0');
      expect(refs.items.map((e) => e.ref.runtimeType), [
        TrackItemRef,
        ExternalLibraryRef,
        ExternalLibraryRef,
        TrackItemRef,
      ]);
      expect(
        refs.items.map((e) => e.id).toSet(),
        hasLength(4),
        reason: 'each entry has its own id',
      );
      entryIds = [for (final e in refs.items) e.id];

      // The legacy playlist view shows only track entries.
      final legacy = await playlistsLegacy.get(playlistId);
      expect(legacy.items.map((i) => i.trackId), [trackId, trackId]);

      await a2.sync();
      final onA2 = await a2.store.playlistEntries(playlistId);
      expect(onA2.map((e) => e.itemId), entryIds);
      expect(onA2.map((e) => e.isExternal), [false, true, true, false]);
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    '5. reorder lists EVERY item; a legacy client editing the mixed playlist gets CLIENT_UPGRADE_REQUIRED',
    () async {
      final reversed = entryIds.reversed.toList();
      await playlistsCapable.reorder(playlistId, reversed);
      final refs = await a1.api.playlistRefs(playlistId);
      expect(refs.items.map((e) => e.id), reversed);

      await expectLater(
        playlistsLegacy.reorder(playlistId, reversed),
        throwsA(
          isA<OwlSonicApiException>().having(
            (e) => e.code,
            'code',
            'CLIENT_UPGRADE_REQUIRED',
          ),
        ),
      );
      await expectLater(
        playlistsLegacy.addItem(
          playlistId,
          itemId: uuid.v7(),
          trackId: trackId,
        ),
        throwsA(
          isA<OwlSonicApiException>().having(
            (e) => e.code,
            'code',
            'CLIENT_UPGRADE_REQUIRED',
          ),
        ),
      );
      entryIds = reversed;
      await a2.sync();
      expect(
        (await a2.store.playlistEntries(playlistId)).map((e) => e.itemId),
        reversed,
      );
    },
    skip: skip,
  );

  test(
    '6. external plays are idempotent by event id and reach device 2',
    () async {
      final event = ExternalPlayEvent(
        id: uuid.v7(),
        externalItemId: externalId,
        playedAt: DateTime.now().toUtc(),
        listenedMs: 61000,
      );
      final first = await a1.api.reportExternalPlays([event]);
      final replay = await a1.api.reportExternalPlays([event]);
      expect((first.accepted, first.duplicates), (1, 0));
      expect((replay.accepted, replay.duplicates), (0, 1));

      await a2.sync();
      final item = (await rows(a2)).single;
      expect(item.playCount, 1, reason: 'the replay did not count twice');
      expect(item.lastPlayedAt, isNotNull);
    },
    skip: skip,
  );

  test('7. progress is last-write-wins by client time', () async {
    final now = DateTime.now().toUtc();
    final put = await a1.api.putProgress(
      ref: ExternalLibraryRef(externalId),
      positionMs: 90000,
      durationMs: 123000,
      clientUpdatedAt: now,
    );
    expect(put.applied, isTrue);
    final stale = await a1.api.putProgress(
      ref: ExternalLibraryRef(externalId),
      positionMs: 1000,
      clientUpdatedAt: now.subtract(const Duration(minutes: 5)),
    );
    expect(stale.applied, isFalse);
    expect(
      stale.progress.positionMs,
      90000,
      reason: 'the stored row is returned',
    );
    final list = await a2.api.progress();
    expect(list.where((p) => p.positionMs == 90000), isNotEmpty);
  }, skip: skip);

  test(
    '8. a legacy cursor with gated events is refused (400 INVALID_SYNC_CURSOR); the app rebootstraps and keeps device files',
    () async {
      final legacyCursor = (await a3.cursor.read())!;
      await expectLater(
        a1.client.getJson(
          '/v1/sync',
          query: {'cursor': legacyCursor},
          headers: capableHeader.headers,
        ),
        throwsA(
          isA<OwlSonicApiException>().having(
            (e) => e.code,
            'code',
            'INVALID_SYNC_CURSOR',
          ),
        ),
      );

      // The legacy device is upgraded: same cursor, now a capable policy.
      final upgraded = await LiveDevice.signIn(
        env!,
        email: a1.live.email!,
        installation: 'live-a3b-$tag',
        capable: true,
      );
      addTearDown(upgraded.close);
      await upgraded.db
          .into(upgraded.db.trackTable)
          .insert(
            TrackTableCompanion.insert(
              id: 'local-only-1',
              title: 'My own file',
              sourceType: 'localFile',
              sourceUri: '/x.mp3',
              pathToFile: const Value('mine.mp3'),
            ),
          );
      await upgraded.cursor.write(legacyCursor);
      await (upgraded.view as dynamic).write('');
      await upgraded.sync();

      expect(
        (await rows(upgraded)).single.itemId,
        externalId,
        reason: 'rebootstrapped as a capable client',
      );
      final ids = (await upgraded.db.select(upgraded.db.trackTable).get()).map(
        (t) => t.id,
      );
      expect(
        ids,
        contains('local-only-1'),
        reason: 'device-owned local state survives',
      );
      expect(ids, contains(trackId));
    },
    skip: skip,
  );

  test(
    '9. delete is a tombstone: device 2 drops the item, the playlist entry stays as unavailable',
    () async {
      await library.remove(externalId);
      await a2.sync();
      expect(await rows(a2), isEmpty);
      final refs = await a1.api.playlistRefs(playlistId);
      final external = refs.items.where((e) => e.ref is ExternalLibraryRef);
      expect(external, hasLength(2));
      expect(external.every((e) => !e.available), isTrue);
      expect(
        (await a2.store.playlistEntries(playlistId)).where((e) => e.isExternal),
        hasLength(2),
      );
    },
    skip: skip,
  );

  test(
    '10. another account sees none of it (list, item, playlist, sync)',
    () async {
      expect((await b.api.externalItems()).items, isEmpty);
      await expectLater(
        b.api.externalItem(externalId),
        throwsA(
          isA<OwlSonicApiException>().having(
            (e) => e.statusCode,
            'status',
            404,
          ),
        ),
      );
      await expectLater(
        b.api.playlistRefs(playlistId),
        throwsA(
          isA<OwlSonicApiException>().having(
            (e) => e.statusCode,
            'status',
            404,
          ),
        ),
      );
      await expectLater(
        b.api.addExternalToPlaylist(
          playlistId,
          entryId: uuid.v7(),
          externalItemId: externalId,
          capabilities: capableHeader,
        ),
        throwsA(
          isA<OwlSonicApiException>().having(
            (e) => e.statusCode,
            'status',
            404,
          ),
        ),
      );
      await b.sync();
      expect(await rows(b), isEmpty);
      expect(await b.store.playlistEntries(playlistId), isEmpty);
      expect(
        (await b.api.progress()).where((p) => p.positionMs == 90000),
        isEmpty,
      );
    },
    skip: skip,
  );
}
