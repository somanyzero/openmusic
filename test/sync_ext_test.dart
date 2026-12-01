import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/remote/owlsonic/owlsonic_sync_parser.dart';
import 'package:owlsonic/layers/data/repositories/cloud_local_store.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_models.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_sync_events.dart';

import 'contract/contract_pin_test.dart' show pinnedContractSha;
import 'owlsonic_sync_apply_test.dart' as sync;
import 'support/openapi_validator.dart';

const _e1 = '018f2c3a-0000-7000-8000-0000000000e1';
const _e2 = '018f2c3a-0000-7000-8000-0000000000e2';
const _pl = '018f2c3a-0000-7000-8000-0000000000a1';
const _i1 = '018f2c3a-0000-7000-8000-0000000000b1';
const _i2 = '018f2c3a-0000-7000-8000-0000000000b2';
const _i3 = '018f2c3a-0000-7000-8000-0000000000b3';
const _h1 = '018f2c3a-0000-7000-8000-0000000000c1';
const _time = '2026-10-23T10:00:00Z';

SyncEvent ev(String type, int version, Map<String, dynamic> payload) =>
    sync.ev(type, version, payload, entity: _pl);

Map<String, dynamic> externalPayload({
  String itemId = _e1,
  String provider = 'spotify',
  String trackId = 'sp-1',
  String title = 'Song',
  bool favorite = false,
}) => {
  'item_id': itemId,
  'provider': provider,
  'provider_track_id': trackId,
  'title': title,
  'artist_name': 'Artist',
  'album_title': null,
  'duration_ms': 200000,
  'artwork_url': null,
  'favorite': favorite,
  'added_at': _time,
  'updated_at': _time,
};

Map<String, dynamic> itemsV2(List<Map<String, dynamic>> items) => {
  'playlist_id': _pl,
  'items': items,
  'updated_at': _time,
};

Map<String, dynamic> trackEntry(String itemId, int position, String trackId) =>
    {
      'item_id': itemId,
      'position': position,
      'ref': {'kind': 'track', 'track_id': trackId},
    };

Map<String, dynamic> externalEntry(String itemId, int position, String ext) => {
  'item_id': itemId,
  'position': position,
  'ref': {'kind': 'external', 'external_item_id': ext},
};

void main() {
  const parser = OwlSonicSyncParser();
  final contract = OpenApiContract.load('docs/contract/openapi.2.0.json');

  test('built against the pinned contract', () {
    expect(pinnedContractSha, startsWith('7afd1ff7'));
  });

  group('parser: sync-ext.v1 events', () {
    test('the handoff delta fixture is contract-valid and fully parsed', () {
      final raw =
          jsonDecode(
                File('test/contract/fixtures/sync_delta_external.json')
                    .readAsStringSync()
                    .replaceAllMapped(
                      RegExp(r'<uuid-(\d+)>'),
                      (m) =>
                          '018f2c3a-0000-7000-8000-${m[1]!.padLeft(12, '0')}',
                    )
                    .replaceAll('<timestamp>', _time)
                    .replaceAll('<cursor>', 'c'),
              )
              as Map<String, dynamic>;
      expect(contract.validate('SyncResponseExt', raw), isEmpty);
      final kinds = [
        for (final e in raw['events'] as List)
          switch (parser.parseOrSkip(
            SyncEvent(
              id: e['id'] as String?,
              type: e['type'] as String,
              version: e['version'] as int,
              entityId: e['entity_id'] as String,
              payload: Map<String, dynamic>.from(e['payload'] as Map),
              createdAt: null,
            ),
          )) {
            SyncEventParsed(:final event) => event.runtimeType,
            SyncEventSkipped() => Null,
          },
      ];
      expect(kinds, [
        LibraryExternalUpsertSyncEvent,
        PlaylistUpsertSyncEvent,
        PlaylistItemsSyncEvent,
        PlaylistItemsSyncEvent,
        PlaylistItemsV2SyncEvent,
      ]);
    });

    test('playlist.items v2 keeps order and duplicates of one song', () {
      final event =
          parser.parse(
                ev(
                  'playlist.items',
                  2,
                  itemsV2([
                    trackEntry(_i1, 0, sync.t1),
                    externalEntry(_i2, 1, _e1),
                    trackEntry(_i3, 2, sync.t1),
                  ]),
                ),
              )
              as PlaylistItemsV2SyncEvent;
      expect(event.entries.map((e) => e.itemId), [_i1, _i2, _i3]);
      expect(event.entries.map((e) => e.isExternal), [false, true, false]);
      expect(event.entries.first.trackId, event.entries.last.trackId);
    });

    test('malformed KNOWN v2 events still reject', () {
      void rejects(SyncEvent e) =>
          expect(() => parser.parse(e), throwsA(isA<SyncEventRejected>()));
      rejects(
        ev(
          'playlist.items',
          2,
          itemsV2([
            {
              'item_id': _i1,
              'position': 0,
              'ref': {'kind': 'external'},
            },
          ]),
        ),
      );
      rejects(
        ev(
          'playlist.items',
          2,
          itemsV2([trackEntry(_i1, 0, sync.t1), trackEntry(_i1, 1, sync.t2)]),
        ),
      );
      rejects(
        ev(
          'playlist.items',
          2,
          itemsV2([trackEntry(_i1, 0, sync.t1), trackEntry(_i2, 0, sync.t2)]),
        ),
      );
      rejects(
        ev(
          'playlist.items',
          2,
          itemsV2([
            {
              'item_id': _i1,
              'position': 0,
              'ref': {'kind': 'alien', 'x': 1},
            },
          ]),
        ),
      );
      rejects(ev('library.external.upsert', 1, {'item_id': _e1}));
      rejects(ev('library.external.delete', 1, {'item_id': 'not-a-uuid'}));
    });

    test('history.append v2 maps a track ref to the ordinary event', () {
      Map<String, dynamic> body(Map<String, dynamic> ref, {int count = 1}) => {
        'event_id': _h1,
        'ref': ref,
        'played_at': _time,
        'listened_ms': 1000,
        'play_count': count,
        'last_played_at': _time,
      };
      expect(
        parser.parse(
          ev('history.append', 2, body({'kind': 'track', 'track_id': sync.t1})),
        ),
        isA<HistoryAppendSyncEvent>(),
      );
      expect(
        parser.parse(
          ev(
            'history.append',
            2,
            body({'kind': 'external', 'external_item_id': _e1}),
          ),
        ),
        isA<ExternalHistoryAppendSyncEvent>(),
      );
      expect(
        () => parser.parse(
          ev(
            'history.append',
            2,
            body({'kind': 'external', 'external_item_id': _e1}, count: 0),
          ),
        ),
        throwsA(isA<SyncEventRejected>()),
      );
    });

    test(
      'unknown FUTURE versions of the new types are skipped, not applied',
      () {
        expect(
          parser.parseOrSkip(ev('library.external.upsert', 2, const {})),
          isA<SyncEventSkipped>(),
        );
        expect(
          parser.parseOrSkip(ev('playlist.items', 3, const {})),
          isA<SyncEventSkipped>(),
        );
      },
    );
  });

  group('local apply of sync-ext.v1', () {
    late AppDatabase db;
    late CloudLocalStore store;

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory());
      store = CloudLocalStore(db);
      await store.apply(
        sync.page([
          sync.ev('library.upsert', 2, sync.libraryV2()),
          sync.ev(
            'library.upsert',
            2,
            sync.libraryV2(trackId: sync.t2),
            entity: sync.t2,
          ),
          ev('playlist.upsert', 1, {
            'playlist_id': _pl,
            'name': 'Road trip',
            'created_at': _time,
            'updated_at': _time,
          }),
        ]),
      );
    });
    tearDown(() => db.close());

    Future<List<ExternalLibraryItemTableData>> externals() =>
        db.select(db.externalLibraryItemTable).get();

    test(
      'external upsert creates, updates and keeps play aggregates',
      () async {
        await store.apply(
          sync.page([ev('library.external.upsert', 1, externalPayload())]),
        );
        expect((await externals()).single.title, 'Song');

        await store.apply(
          sync.page([
            ev('history.append', 2, {
              'event_id': _h1,
              'ref': {'kind': 'external', 'external_item_id': _e1},
              'played_at': _time,
              'listened_ms': 5000,
              'play_count': 3,
              'last_played_at': _time,
            }),
            ev(
              'library.external.upsert',
              1,
              externalPayload(title: 'Renamed', favorite: true),
            ),
          ]),
        );
        final row = (await externals()).single;
        expect(row.title, 'Renamed');
        expect(row.favorite, isTrue);
        expect(
          row.playCount,
          3,
          reason: 'an upsert does not reset local aggregates',
        );
      },
    );

    test('the same play event twice counts once', () async {
      await store.apply(
        sync.page([ev('library.external.upsert', 1, externalPayload())]),
      );
      final play = ev('history.append', 2, {
        'event_id': _h1,
        'ref': {'kind': 'external', 'external_item_id': _e1},
        'played_at': _time,
        'listened_ms': 5000,
        'play_count': 1,
        'last_played_at': _time,
      });
      await store.apply(sync.page([play]));
      await store.apply(sync.page([play]));
      expect(await db.select(db.externalPlayEventTable).get(), hasLength(1));
    });

    test(
      'delete removes the item; the playlist entry survives as unavailable',
      () async {
        await store.apply(
          sync.page([
            ev('library.external.upsert', 1, externalPayload()),
            ev('playlist.items', 2, itemsV2([externalEntry(_i2, 0, _e1)])),
          ]),
        );
        await store.apply(
          sync.page([
            ev('library.external.delete', 1, {
              'item_id': _e1,
              'provider': 'spotify',
              'provider_track_id': 'sp-1',
              'deleted_at': _time,
            }),
          ]),
        );
        expect(await externals(), isEmpty);
        final entries = await store.playlistEntries(_pl);
        expect(entries.single.externalItemId, _e1);
      },
    );

    test(
      'saving the same song again under a new id replaces the old row',
      () async {
        await store.apply(
          sync.page([ev('library.external.upsert', 1, externalPayload())]),
        );
        await store.apply(
          sync.page([
            ev('library.external.upsert', 1, externalPayload(itemId: _e2)),
          ]),
        );
        expect((await externals()).single.itemId, _e2);
      },
    );

    test(
      'mixed playlist: order, duplicates and typed entries are kept',
      () async {
        await store.apply(
          sync.page([
            ev('library.external.upsert', 1, externalPayload()),
            ev(
              'playlist.items',
              2,
              itemsV2([
                trackEntry(_i1, 0, sync.t1),
                externalEntry(_i2, 1, _e1),
                trackEntry(_i3, 2, sync.t1),
              ]),
            ),
          ]),
        );
        final entries = await store.playlistEntries(_pl);
        expect(entries.map((e) => e.itemId), [_i1, _i2, _i3]);
        expect(entries.map((e) => e.position), [0, 1, 2]);
        expect(entries.map((e) => e.isExternal), [false, true, false]);
      },
    );

    test('a v2 list replaces the previous one (reorder, removal)', () async {
      await store.apply(
        sync.page([
          ev(
            'playlist.items',
            2,
            itemsV2([trackEntry(_i1, 0, sync.t1), externalEntry(_i2, 1, _e1)]),
          ),
        ]),
      );
      await store.apply(
        sync.page([
          ev(
            'playlist.items',
            2,
            itemsV2([externalEntry(_i2, 0, _e1), trackEntry(_i1, 1, sync.t1)]),
          ),
        ]),
      );
      expect((await store.playlistEntries(_pl)).map((e) => e.itemId), [
        _i2,
        _i1,
      ]);
    });

    test(
      'a v1 list (the last external entry was removed) clears external entries',
      () async {
        await store.apply(
          sync.page([
            ev(
              'playlist.items',
              2,
              itemsV2([
                trackEntry(_i1, 0, sync.t1),
                externalEntry(_i2, 1, _e1),
              ]),
            ),
          ]),
        );
        await store.apply(
          sync.page([
            ev('playlist.items', 1, {
              'playlist_id': _pl,
              'items': [
                {'item_id': _i1, 'position': 0, 'track_id': sync.t1},
              ],
              'updated_at': _time,
            }),
          ]),
        );
        final entries = await store.playlistEntries(_pl);
        expect(entries.map((e) => e.itemId), [_i1]);
      },
    );

    test('a playlist event for an unknown playlist is ignored', () async {
      await store.apply(
        sync.page([
          sync.ev('playlist.items', 2, {
            'playlist_id': '018f2c3a-0000-7000-8000-00000000ffff',
            'items': [externalEntry(_i2, 0, _e1)],
            'updated_at': _time,
          }, entity: '018f2c3a-0000-7000-8000-00000000ffff'),
        ]),
      );
      expect(await db.select(db.cloudPlaylistExternalItemTable).get(), isEmpty);
    });

    test(
      'a complete snapshot sweeps external items that no longer exist',
      () async {
        await store.apply(
          sync.page([
            ev('library.external.upsert', 1, externalPayload()),
            ev(
              'library.external.upsert',
              1,
              externalPayload(itemId: _e2, trackId: 'sp-2'),
            ),
          ]),
        );
        store.beginSnapshot();
        await store.apply(
          sync.page([
            ev(
              'library.external.upsert',
              1,
              externalPayload(itemId: _e2, trackId: 'sp-2'),
            ),
          ], mode: SyncMode.snapshot),
        );
        expect((await externals()).single.itemId, _e2);
      },
    );

    test(
      'a snapshot with an unreadable newer version never sweeps externals',
      () async {
        await store.apply(
          sync.page([ev('library.external.upsert', 1, externalPayload())]),
        );
        store.beginSnapshot();
        await store.apply(
          sync.page([
            sync.ev('library.upsert', 9, const {}, entity: sync.t1),
          ], mode: SyncMode.snapshot),
        );
        expect(await externals(), hasLength(1));
      },
    );

    test(
      'purge drops the account\'s external data but keeps local files',
      () async {
        await db
            .into(db.trackTable)
            .insert(
              TrackTableCompanion.insert(
                id: 'local01',
                title: 'Mine',
                sourceType: 'localFile',
                sourceUri: '/m.mp3',
                pathToFile: const Value('m.mp3'),
              ),
            );
        await store.apply(
          sync.page([
            ev('library.external.upsert', 1, externalPayload()),
            ev('playlist.items', 2, itemsV2([externalEntry(_i2, 0, _e1)])),
          ]),
        );

        await store.purgeCloudData();

        expect(await externals(), isEmpty);
        expect(
          await db.select(db.cloudPlaylistExternalItemTable).get(),
          isEmpty,
        );
        expect((await db.select(db.trackTable).get()).map((t) => t.id), [
          'local01',
        ]);
      },
    );

    test(
      'clearExternalProjection (back to the legacy view) spares tracks and playlists',
      () async {
        await store.apply(
          sync.page([
            ev('library.external.upsert', 1, externalPayload()),
            ev(
              'playlist.items',
              2,
              itemsV2([
                trackEntry(_i1, 0, sync.t1),
                externalEntry(_i2, 1, _e1),
              ]),
            ),
          ]),
        );
        await store.clearExternalProjection();
        expect(await externals(), isEmpty);
        expect((await store.playlistEntries(_pl)).map((e) => e.itemId), [_i1]);
        expect(await db.select(db.trackTable).get(), hasLength(2));
      },
    );

    test('a page with a malformed external event writes nothing', () async {
      await expectLater(
        store.apply(
          sync.page([
            ev('library.external.upsert', 1, externalPayload()),
            ev('library.external.upsert', 1, {'item_id': _e2}),
          ]),
        ),
        throwsA(isA<SyncEventRejected>()),
      );
      expect(await externals(), isEmpty);
    });
  });
}
