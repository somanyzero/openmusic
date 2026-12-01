import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/repositories/playback_session_repository_impl.dart';

/// v24 adds the unified-Library tables. Everything that existed at v22 and v23
/// (queue slots with duplicates, playback state, ingestion jobs) must survive.
void main() {
  late Directory dir;
  late File file;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('owl_v24_');
    file = File('${dir.path}/m.sqlite');
  });
  tearDown(() => dir.delete(recursive: true));

  Future<void> downgradeTo(int version, List<String> seed) async {
    final db = AppDatabase(NativeDatabase(file));
    await db.customSelect('SELECT 1').get();
    for (final statement in seed) {
      await db.customStatement(statement);
    }
    for (final table in [
      'external_library_item_table',
      'cloud_playlist_external_item_table',
      'external_play_event_table',
      if (version < 23) 'audio_ingestion_job_table',
    ]) {
      await db.customStatement('DROP TABLE $table');
    }
    await db.customStatement('PRAGMA user_version = $version');
    await db.close();
  }

  final seed = [
    for (final id in ['a', 'b'])
      "INSERT INTO track_table (id, title, source_type, source_uri, "
          "path_to_file) VALUES ('$id', '$id', 'localFile', '/$id.mp3', '$id.mp3')",
    "INSERT INTO playback_session_table (id, current_track_id, "
        "current_queue_position, position_milliseconds, shuffle_enabled, "
        "loop_mode, updated_at, current_queue_item_id) VALUES ('current', 'a', "
        "2, 5000, 1, 'all', 1700000000, 'slot-3')",
    for (final (i, t) in ['a', 'b', 'a'].indexed)
      "INSERT INTO playback_queue_item_table (session_id, queue_item_id, "
          "track_id, position) VALUES ('current', 'slot-${i + 1}', '$t', $i)",
    "INSERT INTO playlist_table (id, name, created_at, revision) "
        "VALUES ('pl1', 'Mine', 1700000000, 3)",
    "INSERT INTO playlist_track_table (playlist_id, track_id, position) "
        "VALUES ('pl1', 'a', 0)",
  ];

  for (final from in [22, 23]) {
    test(
      'v$from -> v24 keeps queue slots, duplicates and playback state',
      () async {
        await downgradeTo(from, seed);

        final db = AppDatabase(NativeDatabase(file));
        addTearDown(db.close);
        final loaded = (await PlaybackSessionRepositoryImpl(db).load())!;

        expect(loaded.queueTrackIds, ['a', 'b', 'a']);
        expect(loaded.queueItemIds, ['slot-1', 'slot-2', 'slot-3']);
        expect(loaded.currentQueueItemId, 'slot-3');
        expect(loaded.position, const Duration(seconds: 5));
        expect(loaded.shuffleEnabled, isTrue);
        expect((await db.select(db.playlistTable).get()).single.revision, 3);
        expect(await db.select(db.externalLibraryItemTable).get(), isEmpty);
        expect(
          await db.select(db.cloudPlaylistExternalItemTable).get(),
          isEmpty,
        );
        expect(await db.select(db.externalPlayEventTable).get(), isEmpty);
        final version = await db
            .customSelect('PRAGMA user_version')
            .getSingle();
        expect(version.read<int>('user_version'), 27);
      },
    );
  }

  test('the unique provider index rejects a duplicate song', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    Future<void> insert(String id) => db.customStatement(
      "INSERT INTO external_library_item_table (item_id, provider, "
      "provider_track_id, title, favorite, added_at, updated_at, play_count) "
      "VALUES ('$id', 'spotify', 'x', 't', 0, 1, 1, 0)",
    );
    await insert('e1');
    await expectLater(insert('e2'), throwsA(anything));
  });

  test('v25 -> v26 adds the pending flag and keeps existing plays', () async {
    final old = AppDatabase(NativeDatabase(file));
    await old.customSelect('SELECT 1').get();
    await old.customStatement('DROP INDEX IF EXISTS idx_external_play_pending');
    await old.customStatement(
      'ALTER TABLE external_play_event_table DROP COLUMN pending',
    );
    await old.customStatement(
      "INSERT INTO external_play_event_table (event_id, external_item_id, "
      "played_at, listened_ms) VALUES ('ev1', 'e1', 1700000000, 1000)",
    );
    await old.customStatement('PRAGMA user_version = 25');
    await old.close();

    final db = AppDatabase(NativeDatabase(file));
    addTearDown(db.close);
    final row = (await db.select(db.externalPlayEventTable).get()).single;
    expect(row.eventId, 'ev1');
    expect(row.pending, isFalse, reason: 'old rows were server-confirmed');
    final version = await db.customSelect('PRAGMA user_version').getSingle();
    expect(version.read<int>('user_version'), 27);
  });
}
