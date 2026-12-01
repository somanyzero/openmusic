import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/core/network/owlsonic/client_capabilities.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/repositories/cloud_local_store.dart';
import 'package:owlsonic/layers/data/repositories/external_library_repository.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';

import 'owlsonic_sync_apply_test.dart' as sync;
import 'support/fake_owlsonic_backend.dart';

const _e1 = '018f2c3a-0000-7000-8000-0000000000e1';
const _pl = '018f2c3a-0000-7000-8000-0000000000a1';
const _time = '2026-10-23T10:00:00Z';

Map<String, Object?> item({
  String id = _e1,
  bool favorite = false,
  String title = 'Song',
}) => {
  'id': id,
  'provider': 'spotify',
  'provider_track_id': 'sp-1',
  'title': title,
  'artist_name': 'Artist',
  'album_title': null,
  'duration_ms': 200000,
  'artwork_url': null,
  'favorite': favorite,
  'added_at': _time,
  'updated_at': _time,
};

void main() {
  late FakeCloud cloud;
  late AppDatabase db;
  late CloudLocalStore store;
  late ExternalLibraryRepository repo;
  var enabled = true;
  var syncs = 0;

  setUp(() async {
    enabled = true;
    syncs = 0;
    cloud = FakeCloud(initialTokens: tokens());
    await cloud.session.restore();
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    store = CloudLocalStore(db);
    repo = ExternalLibraryRepository(
      api: OwlSonic2Api(cloud.client),
      store: store,
      isEnabled: () => enabled,
      requestSync: () => syncs++,
      capabilities: () => const ClientCapabilities({'sync-ext.v1'}),
      newEntryId: () => '018f2c3a-0000-7000-8000-0000000000f1',
    );
  });

  Future<List<ExternalLibraryItemTableData>> rows() =>
      db.select(db.externalLibraryItemTable).get();

  test(
    'save shows the item at once and asks for a sync; no audio is involved',
    () async {
      cloud.backend.on(
        'POST /v1/library/external',
        (_) => FakeReply(201, item()),
      );
      final saved = await repo.save(
        provider: 'spotify',
        providerTrackId: 'sp-1',
        title: 'Song',
        artistName: 'Artist',
        artworkUrl: 'http://insecure.example/a.jpg',
      );
      expect(saved.id, _e1);
      expect((await rows()).single.title, 'Song');
      expect(syncs, 1);
      final body = cloud.backend.to('POST /v1/library/external').single.json;
      expect(body.containsKey('artwork_url'), isFalse, reason: 'https only');
      expect(cloud.backend.requests.map((r) => r.path), [
        '/v1/library/external',
      ], reason: 'saving does nothing else');
    },
  );

  test(
    'saving the same song twice stays one row and keeps the favorite',
    () async {
      cloud.backend.on(
        'POST /v1/library/external',
        (_) => FakeReply(201, item(favorite: true)),
      );
      await repo.save(
        provider: 'spotify',
        providerTrackId: 'sp-1',
        title: 'Song',
      );
      cloud.backend.on(
        'POST /v1/library/external',
        (_) => FakeReply(200, item(favorite: true)),
      );
      await repo.save(
        provider: 'spotify',
        providerTrackId: 'sp-1',
        title: 'Song',
      );
      final all = await rows();
      expect(all, hasLength(1));
      expect(all.single.favorite, isTrue);
    },
  );

  test('like = save + favorite; unlike only clears the favorite', () async {
    cloud.backend
      ..on('POST /v1/library/external', (_) => FakeReply(201, item()))
      ..on(
        'PATCH /v1/library/external/$_e1',
        (r) => FakeReply(200, item(favorite: r.json['favorite'] as bool)),
      );
    final liked = await repo.like(
      provider: 'spotify',
      providerTrackId: 'sp-1',
      title: 'Song',
    );
    expect(liked.favorite, isTrue);
    expect((await rows()).single.favorite, isTrue);

    await repo.unlike(_e1);
    final after = await rows();
    expect(after.single.favorite, isFalse);
    expect(
      after,
      hasLength(1),
      reason: 'unlike does not remove it from the Library',
    );
  });

  test('remove deletes the row locally after the server confirms', () async {
    cloud.backend
      ..on('POST /v1/library/external', (_) => FakeReply(201, item()))
      ..on('DELETE /v1/library/external/$_e1', (_) => const FakeReply(204));
    await repo.save(
      provider: 'spotify',
      providerTrackId: 'sp-1',
      title: 'Song',
    );
    await repo.remove(_e1);
    expect(await rows(), isEmpty);
  });

  test('a failed server call changes nothing locally', () async {
    cloud.backend.on(
      'POST /v1/library/external',
      (_) => FakeReply.error(503, 'SERVICE_UNAVAILABLE', retryable: true),
    );
    await expectLater(
      repo.save(provider: 'spotify', providerTrackId: 'sp-1', title: 'Song'),
      throwsA(anything),
    );
    expect(await rows(), isEmpty);
    expect(syncs, 0);
  });

  test('when the server has the feature off nothing is sent', () async {
    enabled = false;
    await expectLater(
      repo.save(provider: 'spotify', providerTrackId: 'sp-1', title: 'Song'),
      throwsA(isA<ValidationFailure>()),
    );
    expect(cloud.backend.requests, isEmpty);
    expect(repo.isAvailable, isFalse);
  });

  test(
    'adding to a playlist sends the capability header and applies the typed list',
    () async {
      await store.apply(
        sync.page([
          sync.ev('library.upsert', 2, sync.libraryV2()),
          sync.ev('playlist.upsert', 1, {
            'playlist_id': _pl,
            'name': 'Mix',
            'created_at': _time,
            'updated_at': _time,
          }, entity: _pl),
        ]),
      );
      cloud.backend
        ..on(
          'POST /v1/playlists/$_pl/external-items',
          (_) => const FakeReply(201, {
            'id': '018f2c3a-0000-7000-8000-0000000000f1',
            'position': 1,
            'ref': {
              'kind': 'external',
              'external_item_id': _e1,
              'track_id': null,
            },
            'title': 'Song',
            'artist_name': null,
            'album_title': null,
            'available': true,
          }),
        )
        ..on(
          'GET /v1/playlists/$_pl/refs',
          (_) => const FakeReply(200, {
            'playlist_id': _pl,
            'items': [
              {
                'id': '018f2c3a-0000-7000-8000-0000000000b1',
                'position': 0,
                'ref': {
                  'kind': 'track',
                  'external_item_id': null,
                  'track_id': sync.t1,
                },
                'title': 'Canon',
                'artist_name': null,
                'album_title': null,
                'available': true,
              },
              {
                'id': '018f2c3a-0000-7000-8000-0000000000f1',
                'position': 1,
                'ref': {
                  'kind': 'external',
                  'external_item_id': _e1,
                  'track_id': null,
                },
                'title': 'Song',
                'artist_name': null,
                'album_title': null,
                'available': true,
              },
              {
                'id': '018f2c3a-0000-7000-8000-0000000000f2',
                'position': 2,
                'ref': {
                  'kind': 'external',
                  'external_item_id': _e1,
                  'track_id': null,
                },
                'title': 'Song',
                'artist_name': null,
                'album_title': null,
                'available': true,
              },
            ],
          }),
        );

      await repo.addToPlaylist(_pl, _e1);

      final post = cloud.backend
          .to('POST /v1/playlists/$_pl/external-items')
          .single;
      expect(post.headers['X-OwlSonic-Capabilities'], 'sync-ext.v1');
      final entries = await store.playlistEntries(_pl);
      expect(entries.map((e) => e.position), [0, 1, 2]);
      expect(
        entries.where((e) => e.isExternal),
        hasLength(2),
        reason: 'the same song twice in a playlist is allowed',
      );
    },
  );
}
