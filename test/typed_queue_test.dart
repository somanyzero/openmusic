import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/shared_playable/shared_playable_snapshot_store.dart';
import 'package:owlsonic/layers/data/repositories/playback_session_repository_impl.dart';
import 'package:owlsonic/layers/domain/entities/playback_session.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:owlsonic/layers/domain/usecases/restore_playback_session_use_case.dart';
import 'package:sqlite3/sqlite3.dart' as raw_sqlite;

const _yt = 'provider:youtube:abc';
const _sc = 'provider:soundcloud:77';

PlaybackSession session(
  List<String> ids, {
  int current = 0,
  List<String>? slots,
  String? currentTrackId,
  Duration position = const Duration(seconds: 30),
}) => PlaybackSession(
  queueTrackIds: ids,
  queueItemIds: slots ?? [for (var i = 0; i < ids.length; i++) 'slot-$i'],
  currentTrackId: currentTrackId ?? ids[current],
  currentQueueItemId: slots?[current] ?? 'slot-$current',
  currentQueuePosition: current,
  position: position,
  shuffleEnabled: true,
  loopMode: PlaybackLoopMode.all,
  updatedAt: DateTime.utc(2026, 10, 23),
);

void main() {
  late AppDatabase db;
  late PlaybackSessionRepositoryImpl repo;
  late SharedPlayableSnapshotStore snapshots;
  var clock = DateTime.utc(2026, 10, 23, 12);

  setUp(() async {
    clock = DateTime.utc(2026, 10, 23, 12);
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    repo = PlaybackSessionRepositoryImpl(db, clock: () => clock);
    snapshots = SharedPlayableSnapshotStore(db, now: () => clock);
    for (final id in ['a', 'b']) {
      await db
          .into(db.trackTable)
          .insert(
            TrackTableCompanion.insert(
              id: id,
              title: id,
              sourceType: 'localFile',
              sourceUri: '/$id.mp3',
              pathToFile: Value('$id.mp3'),
            ),
          );
    }
  });

  group('persistence of provider-item slots', () {
    test(
      'a mixed queue round-trips with duplicates, slots and the playing slot',
      () async {
        await snapshots.save(
          const SharedPlayable(
            provider: 'youtube',
            providerTrackId: 'abc',
            title: 'Yt',
          ),
        );
        await repo.replace(
          session(
            ['a', _yt, 'a', _yt],
            current: 3,
            slots: ['s1', 's2', 's3', 's4'],
          ),
        );

        final loaded = (await repo.load())!;

        expect(loaded.queueTrackIds, ['a', _yt, 'a', _yt]);
        expect(loaded.queueItemIds, ['s1', 's2', 's3', 's4']);
        expect(loaded.currentQueueItemId, 's4');
        expect(loaded.currentQueuePosition, 3);
        expect(
          loaded.currentTrackId,
          _yt,
          reason: 'a provider item has no Track row; the slot says what plays',
        );
        expect(loaded.position, const Duration(seconds: 30));
        expect(loaded.shuffleEnabled, isTrue);
      },
    );

    test(
      'the DB holds no Track row and no fake id for provider slots',
      () async {
        await repo.replace(session([_yt, 'b']));
        final rows = await db.select(db.playbackQueueItemTable).get();
        final provider = rows.firstWhere((r) => r.refKind == 'provider');
        expect(provider.trackId, isNull);
        expect(provider.refId, 'youtube:abc');
        expect((await db.select(db.trackTable).get()).map((t) => t.id), [
          'a',
          'b',
        ]);
        final saved = await db.select(db.playbackSessionTable).getSingle();
        expect(
          saved.currentTrackId,
          isNull,
          reason: 'current slot is a provider item',
        );
      },
    );

    test(
      'deleting a Track removes only its slots; provider slots survive',
      () async {
        await repo.replace(session(['a', _yt, 'b']));
        await (db.delete(db.trackTable)..where((t) => t.id.equals('a'))).go();
        final loaded = (await repo.load())!;
        expect(loaded.queueTrackIds, [_yt, 'b']);
      },
    );

    test('the table refuses a slot that is both or neither', () async {
      Future<void> insert(String kind, String? trackId, String? refId) =>
          db.customStatement(
            "INSERT INTO playback_queue_item_table (session_id, queue_item_id, "
            "track_id, ref_kind, ref_id, position) VALUES ('current', "
            "'x$kind$trackId', ${trackId == null ? 'NULL' : "'$trackId'"}, "
            "'$kind', ${refId == null ? 'NULL' : "'$refId'"}, 9)",
          );
      await repo.replace(session(['a']));
      await expectLater(insert('track', null, null), throwsA(anything));
      await expectLater(
        insert('provider', 'a', 'youtube:abc'),
        throwsA(anything),
      );
      await insert('provider', null, 'youtube:abc');
    });

    test('updating only the playback position keeps provider slots', () async {
      await repo.replace(session([_yt, 'a']));
      await repo.updatePlayback(
        session([_yt, 'a'], position: const Duration(seconds: 99)),
      );
      final loaded = (await repo.load())!;
      expect(loaded.queueTrackIds, [_yt, 'a']);
      expect(loaded.position, const Duration(seconds: 99));
    });
  });

  group('snapshots', () {
    const playable = SharedPlayable(
      provider: 'youtube',
      providerTrackId: 'abc',
      title: 'Title',
      artists: ['A', 'B'],
      album: 'Alb',
      duration: Duration(seconds: 200),
      artworkUrl: 'https://img.example/a.jpg',
    );

    test('save and load keep the display data', () async {
      await snapshots.save(playable);
      expect((await snapshots.loadMany([_yt, 'a', 'provider:nope'])), {
        _yt: playable,
      });
    });

    test(
      'unreferenced old snapshots are collected, referenced and recent ones stay',
      () async {
        await snapshots.save(playable);
        await snapshots.save(
          const SharedPlayable(
            provider: 'soundcloud',
            providerTrackId: '77',
            title: 'Other',
          ),
        );
        await repo.replace(session([_yt])); // only youtube is queued
        clock = clock.add(const Duration(minutes: 5));
        expect(
          await snapshots.collectGarbage(),
          0,
          reason: 'inside the grace period',
        );

        clock = clock.add(const Duration(minutes: 30));
        expect(await snapshots.collectGarbage(), 1);
        expect((await snapshots.loadMany([_yt, _sc])).keys, [_yt]);
      },
    );

    test('toTrack is a player value, never a stored Track', () {
      final track = playable.toTrack();
      expect(track.id, _yt);
      expect(track.isSharedPlayable, isTrue);
      expect(track.providerItemRef!.provider, 'youtube');
      expect(track.providerItemRef!.providerTrackId, 'abc');
      expect(track.isReadyToPlay, isTrue);
      expect(track.filePath, isNull);
      expect(track.artists.map((a) => a.name), ['A', 'B']);
    });
  });

  group('restore', () {
    late RestorePlaybackSessionUseCase restore;

    setUp(() {
      restore = RestorePlaybackSessionUseCase(
        sessions: repo,
        tracks: _Tracks(db),
        sharedTracks: (ids) async => {
          for (final e in (await snapshots.loadMany(ids)).entries)
            e.key: e.value.toTrack(),
        },
      );
    });

    test(
      'a queue with provider items is restored in order, with the playing slot and position',
      () async {
        await snapshots.save(
          const SharedPlayable(
            provider: 'youtube',
            providerTrackId: 'abc',
            title: 'Yt',
            duration: Duration(minutes: 4),
          ),
        );
        await repo.replace(
          session(['a', _yt, _yt], current: 2, slots: ['s1', 's2', 's3']),
        );

        final restored = (await restore())!;

        expect(restored.tracks.map((t) => t.id), ['a', _yt, _yt]);
        expect(restored.queueItemIds, ['s1', 's2', 's3']);
        expect(restored.startIndex, 2);
        expect(restored.position, const Duration(seconds: 30));
        expect(restored.shuffleEnabled, isTrue);
        expect(restored.tracks[1].title, 'Yt');
      },
    );

    test(
      'a provider slot whose display data is gone is dropped like a missing track',
      () async {
        await repo.replace(
          session(['a', _yt, 'b'], current: 2, slots: ['s1', 's2', 's3']),
        );
        final restored = (await restore())!;
        expect(restored.tracks.map((t) => t.id), ['a', 'b']);
        expect(restored.queueItemIds, ['s1', 's3']);
        expect(restored.startIndex, 1);
      },
    );

    test(
      'without the lookup (an old wiring) provider slots are not invented',
      () async {
        await snapshots.save(
          const SharedPlayable(
            provider: 'youtube',
            providerTrackId: 'abc',
            title: 'Yt',
          ),
        );
        await repo.replace(session(['a', _yt]));
        final plain = RestorePlaybackSessionUseCase(
          sessions: repo,
          tracks: _Tracks(db),
        );
        expect((await plain())!.tracks.map((t) => t.id), ['a']);
      },
    );
  });

  group('migration v24 -> v25', () {
    late Directory dir;
    late File file;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('owl_v25_');
      file = File('${dir.path}/m.sqlite');
    });
    tearDown(() => dir.delete(recursive: true));

    /// A v24 database: the queue table in its v24 shape.
    Future<void> v24Database() async {
      final old = AppDatabase(NativeDatabase(file));
      await old.customSelect('SELECT 1').get();
      await old.customStatement('DROP TABLE playback_queue_item_table');
      await old.customStatement('DROP TABLE shared_playable_snapshot_table');
      await old.customStatement('''
CREATE TABLE playback_queue_item_table (
  session_id TEXT NOT NULL REFERENCES playback_session_table(id) ON DELETE CASCADE,
  queue_item_id TEXT NOT NULL,
  track_id TEXT NOT NULL REFERENCES track_table(id) ON DELETE CASCADE,
  position INTEGER NOT NULL,
  wave_session_id TEXT NULL REFERENCES wave_session_table(id) ON DELETE SET NULL,
  PRIMARY KEY (session_id, queue_item_id),
  UNIQUE (session_id, position)
)''');
      for (final s in [
        for (final id in ['a', 'b'])
          "INSERT INTO track_table (id, title, source_type, source_uri, path_to_file) VALUES ('$id', '$id', 'localFile', '/$id.mp3', '$id.mp3')",
        "INSERT INTO playback_session_table (id, current_track_id, current_queue_item_id, current_queue_position, position_milliseconds, shuffle_enabled, loop_mode, updated_at) VALUES ('current', 'a', 'slot-3', 2, 41000, 1, 'all', 1700000000)",
        "INSERT INTO playback_queue_item_table (session_id, queue_item_id, track_id, position) VALUES ('current', 'slot-1', 'a', 0)",
        "INSERT INTO playback_queue_item_table (session_id, queue_item_id, track_id, position) VALUES ('current', 'slot-2', 'b', 1)",
        "INSERT INTO playback_queue_item_table (session_id, queue_item_id, track_id, position) VALUES ('current', 'slot-3', 'a', 2)",
      ]) {
        await old.customStatement(s);
      }
      await old.customStatement('PRAGMA user_version = 24');
      await old.close();
    }

    test(
      'keeps every slot, duplicates, order, current slot and playback state',
      () async {
        await v24Database();
        final upgraded = AppDatabase(NativeDatabase(file));
        addTearDown(upgraded.close);
        final loaded = (await PlaybackSessionRepositoryImpl(upgraded).load())!;

        expect(loaded.queueTrackIds, ['a', 'b', 'a']);
        expect(loaded.queueItemIds, ['slot-1', 'slot-2', 'slot-3']);
        expect(loaded.currentQueueItemId, 'slot-3');
        expect(loaded.position, const Duration(seconds: 41));
        expect(loaded.shuffleEnabled, isTrue);
        final rows = await upgraded
            .select(upgraded.playbackQueueItemTable)
            .get();
        expect(rows.every((r) => r.refKind == 'track'), isTrue);
        final version = await upgraded
            .customSelect('PRAGMA user_version')
            .getSingle();
        expect(version.read<int>('user_version'), 27);
        // The upgraded table can hold a provider slot next to them.
        await PlaybackSessionRepositoryImpl(
          upgraded,
        ).replace(session(['a', _yt]));
        expect(
          (await PlaybackSessionRepositoryImpl(upgraded).load())!.queueTrackIds,
          ['a', _yt],
        );
      },
    );

    test(
      'the migration refuses to touch a database with a legacy leftover and rolls back',
      () async {
        await v24Database();
        // Put the leftover next to the v24 table WITHOUT letting Drift migrate.
        final sqlite = File(file.path);
        expect(sqlite.existsSync(), isTrue);
        final raw = _rawOpen(file.path);
        raw.execute(
          'CREATE TABLE playback_queue_item_table_legacy_v24 (x INTEGER)',
        );
        raw.close();

        final db2 = AppDatabase(NativeDatabase(file));
        await expectLater(
          db2.customSelect('SELECT 1').get(),
          throwsA(anything),
        );
        await db2.close();

        final check = _rawOpen(file.path);
        final count = check
            .select('SELECT COUNT(*) AS n FROM playback_queue_item_table')
            .first['n'];
        final version = check
            .select('PRAGMA user_version')
            .first['user_version'];
        final cols = check
            .select('PRAGMA table_info(playback_queue_item_table)')
            .map((r) => r['name'])
            .toList();
        check.close();
        expect(count, 3);
        expect(
          version,
          24,
          reason: 'a failed upgrade does not bump the version',
        );
        expect(
          cols,
          isNot(contains('ref_kind')),
          reason: 'the v24 table is untouched',
        );
      },
    );
  });
}

class _Tracks implements TrackRepository {
  _Tracks(this.db);
  final AppDatabase db;

  @override
  Future<List<Track>> getTracksByIds(List<String> ids) async {
    final rows = await (db.select(
      db.trackTable,
    )..where((t) => t.id.isIn(ids))).get();
    return [
      for (final r in rows)
        Track(
          id: r.id,
          title: r.title,
          artists: const [],
          duration: const Duration(minutes: 3),
          source: _source,
          addedAt: DateTime.utc(2026),
          filePath: r.pathToFile,
        ),
    ];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

const _source = Source(type: SourceType.localFile, originalUrl: '');

raw_sqlite.Database _rawOpen(String path) => raw_sqlite.sqlite3.open(path);
