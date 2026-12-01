import 'dart:io';

import 'package:drift/native.dart';
import 'package:sqlite3/sqlite3.dart' as raw;
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/repositories/playback_session_repository_impl.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';

/// Schema v20 keyed a saved queue by (session, track). v21 keys it by slot.
void main() {
  late Directory tempDir;
  late File databaseFile;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('owlsonic_queue_v21_');
    databaseFile = File('${tempDir.path}/migration.sqlite');
  });

  tearDown(() => tempDir.delete(recursive: true));

  /// Builds a v20 database: the current schema, with the playback tables put
  /// back in their v20 shape and filled with [seed].
  Future<void> legacyDatabase(List<String> seed) async {
    final db = AppDatabase(NativeDatabase(databaseFile));
    await db.customSelect('SELECT 1').get();
    await db.customStatement('DROP TABLE playback_queue_item_table');
    await db.customStatement(
      'ALTER TABLE playback_session_table DROP COLUMN current_queue_item_id',
    );
    await db.customStatement('''
CREATE TABLE playback_queue_item_table (
  session_id TEXT NOT NULL REFERENCES playback_session_table(id)
    ON DELETE CASCADE,
  track_id TEXT NOT NULL REFERENCES track_table(id) ON DELETE CASCADE,
  position INTEGER NOT NULL,
  PRIMARY KEY (session_id, track_id),
  UNIQUE (session_id, position)
)
''');
    for (final statement in seed) {
      await db.customStatement(statement);
    }
    await db.customStatement('PRAGMA user_version = 20');
    await db.close();
  }

  List<String> tracks(Iterable<String> ids) => [
    for (final id in ids)
      "INSERT INTO track_table (id, title, source_type, source_uri, path_to_file) "
          "VALUES ('$id', '$id', 'localFile', '/$id.mp3', '$id.mp3')",
  ];

  List<String> session({
    required List<String> queue,
    String? current,
    int index = 0,
    int positionMs = 0,
    int shuffle = 0,
    String loop = 'off',
  }) => [
    "INSERT INTO playback_session_table (id, current_track_id, "
        "current_queue_position, position_milliseconds, shuffle_enabled, "
        "loop_mode, updated_at) VALUES ('current', "
        "${current == null ? 'NULL' : "'$current'"}, $index, $positionMs, "
        "$shuffle, '$loop', 1700000000)",
    for (var i = 0; i < queue.length; i++)
      "INSERT INTO playback_queue_item_table (session_id, track_id, position) "
          "VALUES ('current', '${queue[i]}', $i)",
  ];

  test('v20 sessions keep their queue, order and playback state', () async {
    await legacyDatabase([
      ...tracks(['a', 'b', 'c']),
      ...session(
        queue: ['c', 'a', 'b'],
        current: 'a',
        index: 1,
        positionMs: 73000,
        shuffle: 1,
        loop: 'all',
      ),
    ]);

    final db = AppDatabase(NativeDatabase(databaseFile));
    addTearDown(db.close);
    final loaded = await PlaybackSessionRepositoryImpl(db).load();

    expect(loaded!.queueTrackIds, ['c', 'a', 'b']);
    expect(loaded.currentTrackId, 'a');
    expect(loaded.currentQueuePosition, 1);
    expect(loaded.position, const Duration(seconds: 73));
    expect(loaded.shuffleEnabled, isTrue);
    expect(loaded.loopMode, PlaybackLoopMode.all);
    final version = await db.customSelect('PRAGMA user_version').getSingle();
    expect(version.read<int>('user_version'), 27);
  });

  test(
    'every migrated row gets its own slot id and the playing slot',
    () async {
      await legacyDatabase([
        ...tracks(['a', 'b', 'c']),
        ...session(queue: ['a', 'b', 'c'], current: 'b', index: 1),
      ]);

      final db = AppDatabase(NativeDatabase(databaseFile));
      addTearDown(db.close);
      final loaded = await PlaybackSessionRepositoryImpl(db).load();

      final slots = loaded!.queueItemIds!;
      expect(slots, hasLength(3));
      expect(slots.toSet(), hasLength(3));
      expect(slots.every((id) => id.isNotEmpty), isTrue);
      expect(loaded.currentQueueItemId, slots[1]);
    },
  );

  test('a migrated queue can then hold the same track twice', () async {
    await legacyDatabase([
      ...tracks(['a', 'b']),
      ...session(queue: ['a', 'b'], current: 'a'),
    ]);
    final db = AppDatabase(NativeDatabase(databaseFile));
    addTearDown(db.close);
    final repository = PlaybackSessionRepositoryImpl(db);
    final migrated = (await repository.load())!;

    await repository.replace(
      migrated.copyWith(
        queueTrackIds: ['a', 'b', 'a'],
        queueItemIds: [...migrated.queueItemIds!, 'new-slot'],
        queueProvenance: null,
      ),
    );

    final reloaded = await repository.load();
    expect(reloaded!.queueTrackIds, ['a', 'b', 'a']);
    expect(reloaded.queueItemIds!.last, 'new-slot');
    expect(reloaded.queueItemIds!.take(2), migrated.queueItemIds);
  });

  test('foreign keys still cascade and nothing dangles', () async {
    await legacyDatabase([
      ...tracks(['a', 'b']),
      ...session(queue: ['a', 'b'], current: 'a'),
    ]);

    final db = AppDatabase(NativeDatabase(databaseFile));
    addTearDown(db.close);
    await db.customSelect('SELECT 1').get();
    final violations = await db.customSelect('PRAGMA foreign_key_check').get();
    expect(violations, isEmpty);

    await db.customStatement("DELETE FROM track_table WHERE id = 'b'");
    final left = await db
        .customSelect('SELECT track_id FROM playback_queue_item_table')
        .get();
    expect(left.map((row) => row.read<String>('track_id')), ['a']);
    expect(
      (await db
              .customSelect('SELECT COUNT(*) AS n FROM playback_session_table')
              .getSingle())
          .read<int>('n'),
      1,
    );
  });

  test('sessions with nothing playing or no queue migrate cleanly', () async {
    await legacyDatabase([
      ...tracks(['a']),
      ...session(queue: ['a']),
      "UPDATE playback_session_table SET current_track_id = NULL",
    ]);

    final db = AppDatabase(NativeDatabase(databaseFile));
    addTearDown(db.close);
    final row = await db
        .customSelect(
          'SELECT current_queue_item_id AS slot FROM playback_session_table',
        )
        .getSingle();

    expect(row.read<String?>('slot'), isNull);
    expect((await PlaybackSessionRepositoryImpl(db).load())!.queueTrackIds, [
      'a',
    ]);
  });

  test('a v20 database without any session migrates', () async {
    await legacyDatabase(tracks(['a']));

    final db = AppDatabase(NativeDatabase(databaseFile));
    addTearDown(db.close);

    expect(await PlaybackSessionRepositoryImpl(db).load(), isNull);
  });

  test('reopening a migrated database keeps the same slot ids', () async {
    await legacyDatabase([
      ...tracks(['a', 'b']),
      ...session(queue: ['a', 'b'], current: 'b', index: 1),
    ]);
    final first = AppDatabase(NativeDatabase(databaseFile));
    final before = await PlaybackSessionRepositoryImpl(first).load();
    await first.close();

    final second = AppDatabase(NativeDatabase(databaseFile));
    addTearDown(second.close);
    final after = await PlaybackSessionRepositoryImpl(second).load();

    expect(after!.queueItemIds, before!.queueItemIds);
    expect(after.currentQueueItemId, before.currentQueueItemId);
  });

  group('hardening', () {
    Future<List<Map<String, Object?>>> pragma(
      AppDatabase db,
      String statement,
    ) async => [
      for (final row in await db.customSelect(statement).get())
        Map<String, Object?>.of(row.data),
    ];

    test('the migrated table has exactly the fresh v21 shape', () async {
      await legacyDatabase([
        ...tracks(['a', 'b']),
        ...session(queue: ['a', 'b'], current: 'a'),
      ]);
      final migrated = AppDatabase(NativeDatabase(databaseFile));
      addTearDown(migrated.close);
      final fresh = AppDatabase(NativeDatabase.memory());
      addTearDown(fresh.close);

      // Column order may differ (ADD COLUMN appends); everything else must
      // match a fresh v21 database.
      Future<List<String>> columns(AppDatabase db, String table) async => [
        for (final row in await pragma(db, 'PRAGMA table_info($table)'))
          '${row['name']}|${row['type']}|${row['notnull']}|'
              '${row['dflt_value']}|${row['pk']}',
      ]..sort();
      for (final table in [
        'playback_queue_item_table',
        'playback_session_table',
      ]) {
        expect(
          await columns(migrated, table),
          await columns(fresh, table),
          reason: 'columns of $table differ from a fresh v21 database',
        );
        for (final pragmaName in ['foreign_key_list', 'index_list']) {
          expect(
            await pragma(migrated, 'PRAGMA $pragmaName($table)'),
            await pragma(fresh, 'PRAGMA $pragmaName($table)'),
            reason: '$pragmaName of $table differs from a fresh v21 database',
          );
        }
      }
    });

    test('no legacy table or stray object is left behind', () async {
      await legacyDatabase([
        ...tracks(['a']),
        ...session(queue: ['a'], current: 'a'),
      ]);
      final migrated = AppDatabase(NativeDatabase(databaseFile));
      addTearDown(migrated.close);
      final fresh = AppDatabase(NativeDatabase.memory());
      addTearDown(fresh.close);
      const query =
          "SELECT type, name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' "
          'ORDER BY type, name';

      expect(await pragma(migrated, query), await pragma(fresh, query));
      final foreignKeys = await migrated
          .customSelect('PRAGMA foreign_keys')
          .getSingle();
      expect(foreignKeys.read<int>('foreign_keys'), 1);
    });

    test('several sessions and queues migrate row for row', () async {
      await legacyDatabase([
        ...tracks(['a', 'b', 'c', 'd']),
        ...session(queue: ['d', 'c', 'b', 'a'], current: 'c', index: 1),
        "INSERT INTO playback_session_table (id, current_track_id, "
            "current_queue_position, position_milliseconds, shuffle_enabled, "
            "loop_mode, updated_at) VALUES ('other', 'b', 0, 5000, 0, 'one', 1)",
        "INSERT INTO playback_queue_item_table (session_id, track_id, position) "
            "VALUES ('other', 'b', 0), ('other', 'a', 1)",
      ]);

      final migrated = AppDatabase(NativeDatabase(databaseFile));
      addTearDown(migrated.close);
      final rows = await pragma(
        migrated,
        'SELECT session_id, queue_item_id, track_id, position '
        'FROM playback_queue_item_table ORDER BY session_id, position',
      );

      expect(
        rows.map((r) => '${r['session_id']}:${r['track_id']}:${r['position']}'),
        [
          'current:d:0',
          'current:c:1',
          'current:b:2',
          'current:a:3',
          'other:b:0',
          'other:a:1',
        ],
      );
      expect(rows.map((r) => r['queue_item_id']).toSet(), hasLength(6));
      final slots = await pragma(
        migrated,
        'SELECT s.id, s.current_queue_item_id AS slot, q.track_id, q.position '
        'FROM playback_session_table s JOIN playback_queue_item_table q '
        'ON q.queue_item_id = s.current_queue_item_id ORDER BY s.id',
      );
      expect(slots.map((r) => '${r['id']}:${r['track_id']}:${r['position']}'), [
        'current:c:1',
        'other:b:0',
      ]);
    });

    test(
      'cascade and the position constraint still hold after migration',
      () async {
        await legacyDatabase([
          ...tracks(['a', 'b']),
          ...session(queue: ['a', 'b'], current: 'a'),
        ]);
        final db = AppDatabase(NativeDatabase(databaseFile));
        addTearDown(db.close);
        await db.customSelect('SELECT 1').get();

        await expectLater(
          db.customStatement(
            "INSERT INTO playback_queue_item_table "
            "(session_id, queue_item_id, track_id, position) "
            "VALUES ('current', 'dup-position', 'a', 1)",
          ),
          throwsA(anything),
        );
        await db.customStatement("DELETE FROM playback_session_table");
        final left = await pragma(
          db,
          'SELECT COUNT(*) AS n FROM playback_queue_item_table',
        );
        expect(left.single['n'], 0);
      },
    );

    test('a failure part-way rolls the whole migration back', () async {
      await legacyDatabase([
        ...tracks(['a', 'b']),
        ...session(queue: ['a', 'b'], current: 'b', index: 1),
        'CREATE TRIGGER fail_slot BEFORE UPDATE ON playback_session_table '
            "BEGIN SELECT RAISE(ABORT, 'injected failure'); END",
      ]);

      final failing = AppDatabase(NativeDatabase(databaseFile));
      await expectLater(
        failing.customSelect('SELECT 1').get(),
        throwsA(anything),
      );
      await failing.close().catchError((_) {});

      final inspect = raw.sqlite3.open(databaseFile.path);
      expect(inspect.select('PRAGMA user_version').single.values.single, 20);
      final tables = inspect
          .select("SELECT name FROM sqlite_master WHERE type = 'table'")
          .map((row) => row['name'])
          .toSet();
      expect(tables, contains('playback_queue_item_table'));
      expect(tables, isNot(contains('playback_queue_item_table_legacy_v20')));
      final columns = inspect
          .select('PRAGMA table_info(playback_queue_item_table)')
          .map((row) => row['name']);
      expect(columns, isNot(contains('queue_item_id')));
      final sessionColumns = inspect
          .select('PRAGMA table_info(playback_session_table)')
          .map((row) => row['name']);
      expect(sessionColumns, isNot(contains('current_queue_item_id')));
      expect(
        inspect.select('SELECT track_id FROM playback_queue_item_table').length,
        2,
      );
      inspect.execute('DROP TRIGGER fail_slot');
      inspect.close();

      final retry = AppDatabase(NativeDatabase(databaseFile));
      addTearDown(retry.close);
      final loaded = await PlaybackSessionRepositoryImpl(retry).load();
      expect(loaded!.queueTrackIds, ['a', 'b']);
      expect(loaded.currentQueueItemId, loaded.queueItemIds![1]);
    });

    test('upgrading from v19 runs the full chain to v22', () async {
      await legacyDatabase([
        ...tracks(['a', 'b']),
        ...session(queue: ['b', 'a'], current: 'a', index: 1),
      ]);
      final seed = raw.sqlite3.open(databaseFile.path);
      seed.execute('PRAGMA user_version = 19');
      seed.close();

      final db = AppDatabase(NativeDatabase(databaseFile));
      addTearDown(db.close);
      final loaded = await PlaybackSessionRepositoryImpl(db).load();

      expect(loaded!.queueTrackIds, ['b', 'a']);
      expect(loaded.currentQueueItemId, loaded.queueItemIds![1]);
      final version = await db.customSelect('PRAGMA user_version').getSingle();
      expect(version.read<int>('user_version'), 27);
    });
  });
}
