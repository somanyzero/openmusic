import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/domain/entities/playable_ref.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';

/// Remembers the display data of provider songs sitting in the playback queue,
/// so a restart can show and resolve them again. Not a Library, not a cache of
/// audio: just names. Rows live only while a queue slot refers to them.
class SharedPlayableSnapshotStore {
  SharedPlayableSnapshotStore(this._db, {DateTime Function()? now})
    : _now = now ?? DateTime.now;

  final AppDatabase _db;
  final DateTime Function() _now;

  Future<void> save(SharedPlayable playable) =>
      _save(playable, playable.ref.storageKey);

  Future<void> saveDirect(SharedPlayable playable) => _save(
    playable,
    DirectProviderItemRef.of(
      playable.provider,
      playable.providerTrackId,
    ).storageKey,
  );

  Future<void> _save(SharedPlayable playable, String refKey) => _db
      .into(_db.sharedPlayableSnapshotTable)
      .insertOnConflictUpdate(
        SharedPlayableSnapshotTableCompanion.insert(
          refKey: refKey,
          provider: playable.provider,
          providerTrackId: playable.providerTrackId,
          title: playable.title,
          artistsJson: Value(jsonEncode(playable.artists)),
          album: Value(playable.album),
          durationMs: Value(playable.duration?.inMilliseconds),
          artworkUrl: Value(playable.artworkUrl),
          updatedAt: _now(),
        ),
      );

  /// Snapshots by queue id (`provider:<provider>:<id>`, `shared:<id>`, or
  /// `direct:<provider>:<id>`); unknown ids are simply absent.
  Future<Map<String, SharedPlayable>> loadMany(Iterable<String> ids) async {
    final keys = ids.where(isVirtualPlayableId).toSet();
    if (keys.isEmpty) return const {};
    final rows = await (_db.select(
      _db.sharedPlayableSnapshotTable,
    )..where((t) => t.refKey.isIn(keys))).get();
    return {for (final r in rows) r.refKey: _rebuild(r)};
  }

  /// Reconstructs player [Track]s keyed by their virtual queue id so
  /// `direct:<provider>:<id>` snapshots always keep [refKey] as `Track.id`.
  Future<Map<String, Track>> loadTracks(Iterable<String> keys) async {
    final saved = await loadMany(keys);
    return {
      for (final entry in saved.entries)
        entry.key: entry.value.toTrackForKey(entry.key),
    };
  }

  /// Removes snapshots no queue slot refers to, except very recent ones: a
  /// song is saved just before the queue that will hold it is written.
  Future<int> collectGarbage({Duration grace = const Duration(minutes: 10)}) =>
      _db.customUpdate(
        'DELETE FROM shared_playable_snapshot_table WHERE updated_at < ? AND '
        'ref_key NOT IN '
        "(SELECT ref_kind || ':' || ref_id FROM playback_queue_item_table "
        "WHERE ref_kind <> 'track' AND ref_id IS NOT NULL)",
        variables: [Variable<DateTime>(_now().subtract(grace))],
        updates: {_db.sharedPlayableSnapshotTable},
      );

  static SharedPlayable _rebuild(SharedPlayableSnapshotTableData r) {
    final duration = r.durationMs == null
        ? null
        : Duration(milliseconds: r.durationMs!);
    final artists = _artists(r.artistsJson);
    // A shared asset is stored with an empty provider and its id as the
    // provider track id (the table predates asset identities).
    return r.provider.isEmpty
        ? SharedPlayable.asset(
            assetId: r.providerTrackId,
            title: r.title,
            artists: artists,
            album: r.album,
            duration: duration,
            artworkUrl: r.artworkUrl,
          )
        : SharedPlayable(
            provider: r.provider,
            providerTrackId: r.providerTrackId,
            title: r.title,
            artists: artists,
            album: r.album,
            duration: duration,
            artworkUrl: r.artworkUrl,
          );
  }

  static List<String> _artists(String json) {
    try {
      return [for (final a in jsonDecode(json) as List) a as String];
    } on Object {
      return const [];
    }
  }
}
