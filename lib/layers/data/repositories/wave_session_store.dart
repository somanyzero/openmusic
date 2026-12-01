import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/database/wave_session_table.dart';
import 'package:owlsonic/layers/domain/entities/wave_session.dart';
import 'package:owlsonic/layers/domain/services/wave_scope.dart';

/// Owns the `wave_session_table`. Methods take part in the caller's
/// transaction so a Wave is stored together with the queue it generated.
///
/// Every method takes the [WaveOwner] it acts for and only ever sees that
/// owner's rows; there is no call that reads or changes a Wave across owners.
class WaveSessionStore {
  WaveSessionStore(this.database);

  final AppDatabase database;

  /// The resumable Wave of [owner], or null when none is active or its row is
  /// unreadable (the queue it generated is kept either way).
  Future<WaveSession?> loadActive(WaveOwner owner) async {
    final row =
        await (database.select(database.waveSessionTable)..where(
              (t) =>
                  t.ownerKey.equals(owner.key) &
                  t.state.equals(WaveSessionTable.stateActive),
            ))
            .getSingleOrNull();
    if (row == null) return null;
    try {
      return _decode(row);
    } on Object {
      return null;
    }
  }

  /// Ids of every stored Wave of [owner], ended ones included: the only ids
  /// a queue slot of that owner may point at.
  Future<Set<String>> idsOf(WaveOwner owner) async {
    final rows =
        await (database.selectOnly(database.waveSessionTable)
              ..addColumns([database.waveSessionTable.id])
              ..where(database.waveSessionTable.ownerKey.equals(owner.key)))
            .get();
    return {for (final row in rows) row.read(database.waveSessionTable.id)!};
  }

  /// Makes [session] the only active Wave of [owner]. With [createIfMissing]
  /// false only an existing active row of that id and owner is updated: a
  /// write from stale state neither brings back a Wave that was purged nor
  /// ends another one. Returns false, changing nothing, when [session.id]
  /// already belongs to another owner.
  Future<bool> save(
    WaveSession session, {
    required WaveOwner owner,
    required bool createIfMissing,
    required DateTime now,
  }) async {
    final companion = _encode(session, now);
    if (!createIfMissing) {
      await (database.update(database.waveSessionTable)..where(
            (t) =>
                t.id.equals(session.id) &
                t.ownerKey.equals(owner.key) &
                t.state.equals(WaveSessionTable.stateActive),
          ))
          .write(companion);
      return true;
    }
    final existing = await (database.select(
      database.waveSessionTable,
    )..where((t) => t.id.equals(session.id))).getSingleOrNull();
    if (existing != null && existing.ownerKey != owner.key) return false;
    // Whatever a previous context left for someone else is gone for good.
    await (database.delete(
      database.waveSessionTable,
    )..where((t) => t.ownerKey.equals(owner.key).not())).go();
    await _endActive(owner);
    await database
        .into(database.waveSessionTable)
        .insertOnConflictUpdate(companion.copyWith(ownerKey: Value(owner.key)));
    return true;
  }

  /// Ends the active Wave of [owner], if any.
  Future<void> endActive(WaveOwner owner) => _endActive(owner);

  Future<void> _endActive(WaveOwner owner) =>
      (database.update(database.waveSessionTable)..where(
            (t) =>
                t.ownerKey.equals(owner.key) &
                t.state.equals(WaveSessionTable.stateActive),
          ))
          .write(
            const WaveSessionTableCompanion(
              state: Value(WaveSessionTable.stateEnded),
            ),
          );

  /// Ended Waves that no queue slot refers to any more. Run it once the
  /// queue rows of the same transaction are written.
  Future<void> collectGarbage() => database.customStatement(
    'DELETE FROM wave_session_table WHERE state = ? AND id NOT IN '
    '(SELECT wave_session_id FROM playback_queue_item_table '
    'WHERE wave_session_id IS NOT NULL)',
    [WaveSessionTable.stateEnded],
  );

  WaveSessionTableCompanion _encode(WaveSession session, DateTime now) {
    final source = session.source;
    final (type, json) = switch (source) {
      MoodWaveSource() => (
        WaveSourceType.mood,
        {
          'userValence': source.userTarget.valence,
          'userArousal': source.userTarget.arousal,
          'effectiveValence': source.effectiveTarget.valence,
          'effectiveArousal': source.effectiveTarget.arousal,
          'radius': source.radius,
          'mode': source.mode.name,
        },
      ),
      TrackWaveSource() => (
        WaveSourceType.track,
        {
          'trackId': source.trackId,
          'trackTitle': source.trackTitle,
          'imageUrl': source.imageUrl,
          'seedAudioRevision': source.seedAudioRevision,
        },
      ),
      ArtistWaveSource() => (
        WaveSourceType.artist,
        {
          'artistId': source.artistId,
          'artistName': source.artistName,
          'imageUrl': source.imageUrl,
          'globalProfileTrackIds': source.globalProfileTrackIds,
          'representativeTrackIds': source.representativeTrackIds,
        },
      ),
    };
    return WaveSessionTableCompanion(
      id: Value(session.id),
      state: const Value(WaveSessionTable.stateActive),
      sourceType: Value(type.name),
      sourceJson: Value(jsonEncode(json)),
      seedTrackId: Value(session.seedTrackId),
      seedAudioRevision: Value(session.seedAudioRevision),
      recentTrackIdsJson: Value(jsonEncode(session.recentTrackIds)),
      profileTrackIdsJson: Value(jsonEncode(session.profileTrackIds)),
      cycleTrackIdsJson: Value(jsonEncode(session.cycleTrackIds.toList())),
      generationCount: Value(session.generationCount),
      startedAtMicros: Value(session.startedAt.microsecondsSinceEpoch),
      updatedAt: Value(now),
    );
  }

  WaveSession _decode(WaveSessionTableData row) {
    final json = jsonDecode(row.sourceJson) as Map<String, dynamic>;
    List<String> ids(Object? value) => [
      for (final id in value as List<dynamic>) id as String,
    ];
    final type = WaveSourceType.values.byName(row.sourceType);
    final WaveSource source = switch (type) {
      WaveSourceType.mood => MoodWaveSource(
        userTarget: MoodPoint(
          valence: (json['userValence'] as num).toDouble(),
          arousal: (json['userArousal'] as num).toDouble(),
        ),
        effectiveTarget: MoodPoint(
          valence: (json['effectiveValence'] as num).toDouble(),
          arousal: (json['effectiveArousal'] as num).toDouble(),
        ),
        radius: (json['radius'] as num).toDouble(),
        mode: MoodWaveMode.values.byName(json['mode'] as String),
      ),
      WaveSourceType.track => TrackWaveSource(
        trackId: json['trackId'] as String,
        trackTitle: json['trackTitle'] as String?,
        imageUrl: json['imageUrl'] as String?,
        seedAudioRevision: json['seedAudioRevision'] as int?,
      ),
      WaveSourceType.artist => ArtistWaveSource(
        artistId: json['artistId'] as String,
        artistName: json['artistName'] as String?,
        imageUrl: json['imageUrl'] as String?,
        globalProfileTrackIds: ids(json['globalProfileTrackIds']),
        representativeTrackIds: ids(json['representativeTrackIds']),
      ),
    };
    return WaveSession.restore(
      id: row.id,
      source: source,
      startedAt: DateTime.fromMicrosecondsSinceEpoch(row.startedAtMicros),
      seedTrackId: row.seedTrackId,
      seedAudioRevision: row.seedAudioRevision,
      recentTrackIds: ids(jsonDecode(row.recentTrackIdsJson)),
      profileTrackIds: ids(jsonDecode(row.profileTrackIdsJson)),
      cycleTrackIds: ids(jsonDecode(row.cycleTrackIdsJson)).toSet(),
      generationCount: row.generationCount,
    );
  }
}
