import 'dart:async';

import 'package:drift/drift.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/domain/entities/playlist_smart_cleanup.dart';
import 'package:owlsonic/layers/domain/repositories/playlist_archive_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:uuid/uuid.dart';

class DriftPlaylistArchiveRepository implements PlaylistArchiveRepository {
  DriftPlaylistArchiveRepository({
    required AppDatabase database,
    required AccountScope scope,
    required TrackRepository tracks,
    DateTime Function()? now,
  }) : _database = database,
       _scope = scope,
       _tracks = tracks,
       _now = now ?? DateTime.now;

  final AppDatabase _database;
  final AccountScope _scope;
  final TrackRepository _tracks;
  final DateTime Function() _now;
  final _uuid = const Uuid();

  String get _ownerKey => _scope.ownerKey ?? '_device';

  @override
  Future<ArchivedPlaylistTrack> archiveTrack({
    required String playlistId,
    required String playlistName,
    required String trackId,
    required CleanupReason reason,
    String? reasonDetail,
  }) async {
    final id = _uuid.v4();
    final archivedAt = _now().toUtc();
    await _database
        .into(_database.archivedPlaylistTrackTable)
        .insert(
          ArchivedPlaylistTrackTableCompanion.insert(
            id: id,
            ownerKey: Value(_ownerKey),
            playlistId: playlistId,
            playlistName: playlistName,
            trackId: trackId,
            reason: reason.name,
            reasonDetail: Value(reasonDetail),
            archivedAt: archivedAt,
          ),
        );
    final track = await _tracks.getTrackById(trackId);
    return ArchivedPlaylistTrack(
      id: id,
      playlistId: playlistId,
      playlistName: playlistName,
      trackId: trackId,
      reason: reason,
      reasonDetail: reasonDetail,
      archivedAt: archivedAt,
      track: track,
    );
  }

  @override
  Future<List<ArchivedPlaylistTrack>> getArchivedTracks() async {
    final rows =
        await (_database.select(_database.archivedPlaylistTrackTable)
              ..where((t) => t.ownerKey.equals(_ownerKey))
              ..orderBy([(t) => OrderingTerm.desc(t.archivedAt)]))
            .get();
    return _hydrate(rows);
  }

  @override
  Stream<List<ArchivedPlaylistTrack>> watchArchivedTracks() {
    return Stream<List<ArchivedPlaylistTrack>>.multi((controller) {
      StreamSubscription<List<ArchivedPlaylistTrack>>? innerSub;

      void subscribe() {
        final owner = _ownerKey;
        innerSub?.cancel();
        innerSub =
            (_database.select(_database.archivedPlaylistTrackTable)
                  ..where((t) => t.ownerKey.equals(owner))
                  ..orderBy([(t) => OrderingTerm.desc(t.archivedAt)]))
                .watch()
                .asyncMap(_hydrate)
                .listen(controller.add, onError: controller.addError);
      }

      void onScopeChanged(String? _, String? _) => subscribe();

      _scope.addListener(onScopeChanged);
      subscribe();

      controller.onCancel = () async {
        _scope.removeListener(onScopeChanged);
        await innerSub?.cancel();
      };
    });
  }

  @override
  Future<void> deleteArchivedTrack(String archiveId) async {
    await (_database.delete(_database.archivedPlaylistTrackTable)
          ..where((t) => t.id.equals(archiveId) & t.ownerKey.equals(_ownerKey)))
        .go();
  }

  @override
  Future<void> dismissSuggestion({
    required String playlistId,
    required String itemKey,
    required CleanupReason reason,
  }) async {
    await _database
        .into(_database.playlistCleanupDismissalTable)
        .insertOnConflictUpdate(
          PlaylistCleanupDismissalTableCompanion.insert(
            ownerKey: Value(_ownerKey),
            playlistId: playlistId,
            itemKey: itemKey,
            reason: reason.name,
            dismissedAt: _now().toUtc(),
          ),
        );
  }

  @override
  Future<Set<String>> getDismissedKeys(String playlistId) async {
    final rows =
        await (_database.select(_database.playlistCleanupDismissalTable)..where(
              (t) =>
                  t.ownerKey.equals(_ownerKey) &
                  t.playlistId.equals(playlistId),
            ))
            .get();
    return {for (final row in rows) '${row.reason}:${row.itemKey}'};
  }

  Future<List<ArchivedPlaylistTrack>> _hydrate(
    List<ArchivedPlaylistTrackTableData> rows,
  ) async {
    if (rows.isEmpty) return const [];
    final trackIds = rows.map((r) => r.trackId).toSet().toList(growable: false);
    final loadedTracks = await _tracks.getTracksByIds(trackIds);
    final byId = {for (final t in loadedTracks) t.id: t};
    return [
      for (final row in rows)
        ArchivedPlaylistTrack(
          id: row.id,
          playlistId: row.playlistId,
          playlistName: row.playlistName,
          trackId: row.trackId,
          reason: CleanupReason.fromName(row.reason),
          reasonDetail: row.reasonDetail,
          archivedAt: row.archivedAt,
          track: byId[row.trackId],
        ),
    ];
  }
}
