import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:convert';
import 'dart:math' as math;

import 'package:drift/drift.dart';
import 'package:owlsonic/core/services/cloud/sync_engine.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/database/wave_session_table.dart';
import 'package:owlsonic/layers/data/datasources/remote/owlsonic/owlsonic_sync_parser.dart';
import 'package:owlsonic/layers/data/repositories/track_embedding_repository_impl.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_artwork.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/layers/domain/repositories/owlsonic2_ports.dart'
    show MixedPlaylistEntry;
import 'package:owlsonic/layers/domain/services/wave_scope.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_models.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_sync_events.dart';
import 'package:owlsonic/layers/domain/entities/music_analysis.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track_embedding.dart';
import 'package:owlsonic/layers/domain/entities/track_emotion_analysis.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';

export 'package:owlsonic/layers/domain/entities/cloud/cloud_artwork.dart';
export 'package:owlsonic/layers/domain/repositories/owlsonic2_ports.dart'
    show MixedPlaylistEntry;

/// Pipeline identifiers of synced canonical analysis in the shared
/// embedding/emotion tables.
class CloudAnalysisPipeline {
  const CloudAnalysisPipeline._();
  static const preprocessingVersion = 'owlsonic-cloud-v1';
  static const emotionModelId = 'owlsonic-cloud-emotion';
  static const emotionRepresentation = 'audio.emotion.global';
}

/// Writes OwlSonic cloud state into the local database. Every apply is
/// idempotent; sync pages are applied in one transaction.
class CloudLocalStore implements SyncEventApplier {
  CloudLocalStore(
    this.db, {
    OwlSonicSyncParser parser = const OwlSonicSyncParser(),
    DateTime Function()? now,
    WaveScope? waveScope,
  }) : _parser = parser,
       _now = now ?? (() => DateTime.now().toUtc()),
       _waveScope = waveScope;

  final AppDatabase db;
  final OwlSonicSyncParser _parser;
  final DateTime Function() _now;
  final WaveScope? _waveScope;

  static final _sourceType = SourceType.owlsonic.name;

  final _rekeyedTracks =
      StreamController<({String oldId, String newId})>.broadcast(sync: true);
  final _purgedOrDeletedTrackIds = StreamController<Set<String>>.broadcast(
    sync: true,
  );
  int _txDepth = 0;
  final _pendingDeletedIds = <String>{};
  bool _waveSettledByStore = false;

  /// Emits `(oldId, newId)` after a migrated local track is re-keyed to its
  /// cloud track id and the transaction has committed.
  Stream<({String oldId, String newId})> get rekeyedTracks =>
      _rekeyedTracks.stream;

  /// Emits track ids removed from `track_table` by `library.delete`, snapshot
  /// sweeps, or account purge after the transaction has committed.
  Stream<Set<String>> get purgedOrDeletedTrackIds =>
      _purgedOrDeletedTrackIds.stream;

  Future<void> dispose() async {
    await _rekeyedTracks.close();
    await _purgedOrDeletedTrackIds.close();
  }

  Future<T> _runInTransaction<T>(Future<T> Function() action) async {
    _txDepth++;
    try {
      final result = await db.transaction(action);
      if (_txDepth == 1 && _pendingDeletedIds.isNotEmpty) {
        final deleted = Set<String>.unmodifiable(_pendingDeletedIds.toSet());
        _pendingDeletedIds.clear();
        if (!_purgedOrDeletedTrackIds.isClosed) {
          _purgedOrDeletedTrackIds.add(deleted);
        }
      }
      return result;
    } catch (_) {
      if (_txDepth == 1) _pendingDeletedIds.clear();
      rethrow;
    } finally {
      _txDepth--;
    }
  }

  // ── Sync ─────────────────────────────────────────────────────────────────

  /// Parses the whole page first: one malformed event of a known type rejects
  /// the page before anything is written, so the cursor stays where it was.
  /// Events of an unknown type or version are skipped (and counted in the
  /// log); the accounts that skipped them re-bootstrap once this client
  /// learns them, see [OwlSonicSyncParser.supportEpoch].
  @override
  Future<void> apply(SyncPage page) async {
    final events = <CloudSyncEvent>[];
    final skipped = <SyncEventSkipped>[];
    try {
      for (final raw in page.events) {
        switch (_parser.parseOrSkip(raw)) {
          case SyncEventParsed(:final event):
            events.add(event);
          case final SyncEventSkipped skip:
            skipped.add(skip);
        }
      }
    } on SyncEventRejected catch (rejected) {
      await AppLogger.warning(
        'Sync page rejected: ${rejected.reason}',
        operation: 'owlsonic.sync.parse',
        error:
            'type=${rejected.type} version=${rejected.version} '
            'event_id=${rejected.eventId}',
      );
      rethrow;
    }
    if (skipped.isNotEmpty) {
      await AppLogger.warning(
        'Sync page skipped ${skipped.length} unsupported event(s)',
        operation: 'owlsonic.sync.skipped',
        error: _describeSkipped(skipped),
      );
    }
    final sweep = _snapshotSeen;
    // A newer version of a known event may carry the very row this snapshot
    // would otherwise sweep as absent: keep every local row in that case.
    if (sweep != null &&
        skipped.any((s) => s.reason == SyncSkipReason.unknownVersion)) {
      sweep.sweepUnsafe = true;
    }
    await _runInTransaction(() async {
      for (final event in events) {
        await applyEvent(event);
        if (sweep != null && page.mode == SyncMode.snapshot) {
          switch (event) {
            case LibraryUpsertSyncEvent(:final item):
              sweep.tracks.add(item.id);
            case PlaylistUpsertSyncEvent(:final playlistId):
              sweep.playlists.add(playlistId);
            case LibraryExternalUpsertSyncEvent(:final itemId):
              sweep.externalItems.add(itemId);
            default:
              break;
          }
        }
      }
      if (sweep != null &&
          !sweep.sweepUnsafe &&
          page.mode == SyncMode.snapshot &&
          !page.hasMore) {
        await _sweepAfterSnapshot(sweep);
      }
    });
    if (page.mode != SyncMode.snapshot || !page.hasMore) _snapshotSeen = null;
  }

  _SnapshotSeen? _snapshotSeen;

  /// Called before a bootstrap that starts from its first page (no cursor).
  /// Cloud rows absent from the complete snapshot are then removed. A
  /// snapshot resumed mid-way never sweeps, since earlier pages are unknown.
  void beginSnapshot() => _snapshotSeen = _SnapshotSeen();

  /// Seen ids are matched in Dart and stale ids deleted in chunks: binding a
  /// whole library as SQL variables exceeds SQLite's variable limit.
  Future<void> _sweepAfterSnapshot(_SnapshotSeen seen) async {
    final stale =
        (await (db.selectOnly(db.trackTable)
                  ..addColumns([db.trackTable.id])
                  ..where(db.trackTable.sourceType.equals(_sourceType)))
                .get())
            .map((row) => row.read(db.trackTable.id)!)
            .where((id) => !seen.tracks.contains(id))
            .toList();
    for (final chunk in _chunks(stale)) {
      await _deleteTrackRows(chunk);
    }
    final playlists = (await db.select(db.cloudPlaylistTable).get())
        .map((p) => p.playlistId)
        .where((id) => !seen.playlists.contains(id))
        .toList();
    for (final chunk in _chunks(playlists)) {
      await (db.delete(db.playlistTable)..where((t) => t.id.isIn(chunk))).go();
    }
    final staleExternal = (await db.select(db.externalLibraryItemTable).get())
        .map((row) => row.itemId)
        .where((id) => !seen.externalItems.contains(id))
        .toList();
    for (final chunk in _chunks(staleExternal)) {
      await _deleteExternalRows(chunk);
    }
  }

  static Iterable<List<String>> _chunks(List<String> ids) sync* {
    const size = 200;
    for (var start = 0; start < ids.length; start += size) {
      yield ids.sublist(start, math.min(start + size, ids.length));
    }
  }

  Future<void> applyEvent(CloudSyncEvent event) => switch (event) {
    LibraryUpsertSyncEvent(:final item, :final hasPersonalState) =>
      upsertLibraryItem(item, hasPersonalState: hasPersonalState),
    LibraryDeleteSyncEvent(:final trackId) => deleteLibraryItem(trackId),
    AnalysisUpsertSyncEvent(:final trackId, :final analysis) => _applyAnalysis(
      trackId,
      analysis,
    ),
    PlaylistUpsertSyncEvent() => _upsertPlaylist(
      event.playlistId,
      name: event.name,
      createdAt: event.createdAt,
      updatedAt: event.updatedAt,
    ),
    PlaylistDeleteSyncEvent(:final playlistId) => deletePlaylist(playlistId),
    // v1 is the list without external items: it also ends any external entry
    // the playlist had (the last one was removed, or this is a legacy view).
    PlaylistItemsSyncEvent(:final playlistId, :final items) =>
      replacePlaylistEntries(playlistId, [
        for (final item in items)
          CloudPlaylistEntryRef(
            itemId: item.itemId,
            position: item.position,
            trackId: item.trackId,
          ),
      ]),
    HistoryAppendSyncEvent() => _appendHistory(event),
    LibraryExternalUpsertSyncEvent() => _upsertExternal(event),
    LibraryExternalDeleteSyncEvent(:final itemId) => _deleteExternal(itemId),
    PlaylistItemsV2SyncEvent(:final playlistId, :final entries) =>
      replacePlaylistEntries(playlistId, entries),
    ExternalHistoryAppendSyncEvent() => _appendExternalHistory(event),
  };

  // ── Library ──────────────────────────────────────────────────────────────

  Future<void> upsertLibraryItem(
    CloudLibraryItem item, {
    bool hasPersonalState = true,
    bool skipLocalDedupLookup = false,
  }) async {
    String? rekeyedOldId;
    await db.transaction(() async {
      final trackId = item.id;
      final existingTrack = await (db.select(
        db.trackTable,
      )..where((t) => t.id.equals(trackId))).getSingleOrNull();
      final existingCloud = await _cloudRow(trackId);

      final title = item.customTitle ?? item.title;
      final artist = item.customArtistName ?? item.artistName;
      final album = item.customAlbumTitle ?? item.albumTitle;

      final matchedLocal = existingTrack == null && !skipLocalDedupLookup
          ? await _findMatchingLocalTrackForCloudItem(item)
          : null;

      if (existingTrack == null) {
        final inheritedImageUrl =
            matchedLocal?.imageUrl != null &&
                cloudArtworkTrackId(matchedLocal!.imageUrl) == null
            ? matchedLocal.imageUrl
            : (item.hasArtwork ? cloudArtworkUri(trackId) : null);
        await db
            .into(db.trackTable)
            .insert(
              TrackTableCompanion.insert(
                id: trackId,
                title: title,
                sourceType: _sourceType,
                sourceUri: 'owlsonic:track/$trackId',
                pathToFile: Value(matchedLocal?.pathToFile),
                contentIdentity: Value(matchedLocal?.contentIdentity),
                durationMs: Value(item.duration.inMilliseconds),
                addedAt: Value(item.addedAt),
                album: Value(album),
                imageUrl: Value(inheritedImageUrl),
                likeLevel: Value(
                  item.favorite ? 1 : (matchedLocal?.likeLevel ?? 0),
                ),
              ),
            );
      } else {
        final changed =
            existingTrack.title != title ||
            existingTrack.album != album ||
            existingTrack.durationMs != item.duration.inMilliseconds;
        final keepsLocalArtwork =
            existingTrack.imageUrl != null &&
            cloudArtworkTrackId(existingTrack.imageUrl) == null;
        await (db.update(
          db.trackTable,
        )..where((t) => t.id.equals(trackId))).write(
          TrackTableCompanion(
            title: Value(title),
            album: Value(album),
            durationMs: Value(item.duration.inMilliseconds),
            sourceType: Value(_sourceType),
            addedAt: Value(item.addedAt),
            imageUrl: keepsLocalArtwork
                ? const Value.absent()
                : Value(item.hasArtwork ? cloudArtworkUri(trackId) : null),
            metadataRevision: changed
                ? Value(existingTrack.metadataRevision + 1)
                : const Value.absent(),
          ),
        );
      }
      await _replaceArtists(trackId, artist);

      final keepPersonal = !hasPersonalState && existingCloud != null;
      await db
          .into(db.cloudLibraryItemTable)
          .insertOnConflictUpdate(
            CloudLibraryItemTableCompanion.insert(
              trackId: trackId,
              canonicalTitle: item.title,
              canonicalArtistName: Value(item.artistName),
              canonicalAlbumTitle: Value(item.albumTitle),
              albumArtist: Value(item.albumArtist),
              trackNumber: Value(item.trackNumber),
              discNumber: Value(item.discNumber),
              year: Value(item.year),
              genresJson: Value(jsonEncode(item.genres)),
              durationMs: item.duration.inMilliseconds,
              hasArtwork: item.hasArtwork,
              analysisStatus: item.analysisStatus.name,
              customTitle: Value(item.customTitle),
              customArtistName: Value(item.customArtistName),
              customAlbumTitle: Value(item.customAlbumTitle),
              favorite: Value(
                keepPersonal ? existingCloud.favorite : item.favorite,
              ),
              customValence: Value(
                keepPersonal ? existingCloud.customValence : item.customValence,
              ),
              customArousal: Value(
                keepPersonal ? existingCloud.customArousal : item.customArousal,
              ),
              playCount: Value(
                keepPersonal ? existingCloud.playCount : item.playCount,
              ),
              lastPlayedAt: Value(
                keepPersonal ? existingCloud.lastPlayedAt : item.lastPlayedAt,
              ),
              addedAt: item.addedAt,
              updatedAt: item.updatedAt,
            ),
          );
      await _refreshPersonalMood(trackId);

      if (matchedLocal != null && matchedLocal.id != trackId) {
        await _rekeyReferencesInTransaction(
          oldId: matchedLocal.id,
          newId: trackId,
        );
        await _deleteTrackRows([matchedLocal.id], notifyDeleted: false);
        rekeyedOldId = matchedLocal.id;
      }
    });
    if (rekeyedOldId != null && !_rekeyedTracks.isClosed) {
      _rekeyedTracks.add((oldId: rekeyedOldId!, newId: item.id));
    }
  }

  /// Removes a track that left the library: its row, analysis, playlist
  /// references and caches. Never touches files on disk.
  Future<void> deleteLibraryItem(String trackId) => _runInTransaction(() async {
    await (db.delete(
      db.cloudPlaylistItemTable,
    )..where((t) => t.trackId.equals(trackId))).go();
    await _deleteTrackRows([trackId]);
  });

  // ── Analysis ─────────────────────────────────────────────────────────────

  Future<void> _applyAnalysis(
    String trackId,
    CloudCanonicalAnalysis? analysis,
  ) async {
    final track = await (db.select(
      db.trackTable,
    )..where((t) => t.id.equals(trackId))).getSingleOrNull();
    // Analysis always follows its library item; a stray one has no owner.
    if (track == null) return;

    if (analysis == null) {
      await _dropAnalysis(trackId);
      await _setStatus(trackId, CloudAnalysisStatus.failed);
      await _refreshPersonalMood(trackId);
      return;
    }

    final current = await (db.select(
      db.cloudAnalysisTable,
    )..where((t) => t.trackId.equals(trackId))).getSingleOrNull();
    // Never let an older replayed analysis overwrite a newer one.
    if (current != null && current.analysisVersion > analysis.analysisVersion) {
      return;
    }

    await _dropAnalysis(trackId);
    final now = _now();
    await db
        .into(db.cloudAnalysisTable)
        .insert(
          CloudAnalysisTableCompanion.insert(
            trackId: trackId,
            analysisVersion: analysis.analysisVersion,
            embeddingModel: analysis.embeddingModel,
            embeddingVersion: analysis.embeddingVersion,
            embeddingDimension: analysis.embeddingDimension,
            emotionVersion: analysis.emotionVersion,
            valence: analysis.valence,
            arousal: analysis.arousal,
            updatedAt: now,
          ),
        );
    await TrackEmbeddingRepositoryImpl(db).save(
      TrackEmbedding(
        trackId: trackId,
        modality: TrackEmbeddingModality.audio,
        modelId: analysis.embeddingModel,
        modelVersion: analysis.embeddingVersion,
        preprocessingVersion: CloudAnalysisPipeline.preprocessingVersion,
        provider: TrackEmbeddingProvider.server,
        audioRevision: track.audioRevision,
        dimensions: analysis.embeddingDimension,
        vector: analysis.embedding,
        createdAt: now,
      ),
    );
    await db
        .into(db.trackEmotionAnalysisTable)
        .insert(
          TrackEmotionAnalysisTableCompanion.insert(
            id: 'owlsonic:$trackId',
            trackId: trackId,
            representation: CloudAnalysisPipeline.emotionRepresentation,
            modelId: CloudAnalysisPipeline.emotionModelId,
            modelVersion: analysis.emotionVersion,
            preprocessingVersion: CloudAnalysisPipeline.preprocessingVersion,
            contentRevision: cloudEmotionContentRevision,
            audioRevision: track.audioRevision,
            valence: Value(analysis.valence),
            arousal: Value(analysis.arousal),
            analyzedAt: now,
          ),
        );
    await _setStatus(trackId, CloudAnalysisStatus.ready);
    await _refreshPersonalMood(trackId);
  }

  Future<void> _dropAnalysis(String trackId) async {
    await (db.delete(
      db.cloudAnalysisTable,
    )..where((t) => t.trackId.equals(trackId))).go();
    await (db.delete(db.trackEmbeddingTable)..where(
          (t) =>
              t.trackId.equals(trackId) &
              t.preprocessingVersion.equals(
                CloudAnalysisPipeline.preprocessingVersion,
              ),
        ))
        .go();
    await (db.delete(db.trackEmotionAnalysisTable)..where(
          (t) =>
              t.trackId.equals(trackId) &
              t.modelId.equals(CloudAnalysisPipeline.emotionModelId),
        ))
        .go();
  }

  Future<void> _setStatus(String trackId, CloudAnalysisStatus status) =>
      (db.update(
        db.cloudLibraryItemTable,
      )..where((t) => t.trackId.equals(trackId))).write(
        CloudLibraryItemTableCompanion(analysisStatus: Value(status.name)),
      );

  /// Projects personal `custom_valence`/`custom_arousal` into the Mood Map's
  /// personal position: custom value per axis, canonical for the other one.
  /// Canonical values themselves are never modified.
  Future<void> _refreshPersonalMood(String trackId) async {
    final cloud = await _cloudRow(trackId);
    final remove = (db.delete(db.personalMoodAdjustmentTable)
      ..where((t) => t.trackId.equals(trackId)));
    if (cloud == null ||
        (cloud.customValence == null && cloud.customArousal == null)) {
      await remove.go();
      return;
    }
    final canonical = await (db.select(
      db.cloudAnalysisTable,
    )..where((t) => t.trackId.equals(trackId))).getSingleOrNull();
    final valence = cloud.customValence ?? canonical?.valence;
    final arousal = cloud.customArousal ?? canonical?.arousal;
    if (valence == null || arousal == null) {
      await remove.go();
      return;
    }
    await db
        .into(db.personalMoodAdjustmentTable)
        .insertOnConflictUpdate(
          PersonalMoodAdjustmentTableCompanion.insert(
            trackId: trackId,
            valence: valence,
            arousal: arousal,
            updatedAt: cloud.updatedAt,
          ),
        );
  }

  // ── Playlists ────────────────────────────────────────────────────────────

  Future<void> _upsertPlaylist(
    String playlistId, {
    required String name,
    required DateTime createdAt,
    required DateTime updatedAt,
  }) async {
    final existing = await (db.select(
      db.playlistTable,
    )..where((t) => t.id.equals(playlistId))).getSingleOrNull();
    if (existing == null) {
      await db
          .into(db.playlistTable)
          .insert(
            PlaylistTableCompanion.insert(
              id: playlistId,
              name: name,
              createdAt: createdAt,
            ),
          );
    } else if (existing.name != name) {
      await (db.update(
        db.playlistTable,
      )..where((t) => t.id.equals(playlistId))).write(
        PlaylistTableCompanion(
          name: Value(name),
          revision: Value(existing.revision + 1),
        ),
      );
    }
    await db
        .into(db.cloudPlaylistTable)
        .insertOnConflictUpdate(
          CloudPlaylistTableCompanion.insert(
            playlistId: playlistId,
            updatedAt: updatedAt,
          ),
        );
  }

  Future<void> deletePlaylist(String playlistId) =>
      (db.delete(db.playlistTable)..where((t) => t.id.equals(playlistId))).go();

  /// Replaces the ordered item list. The local playlist-track projection keeps
  /// one row per track (first occurrence) for tracks present locally.
  Future<void> replacePlaylistItems(
    String playlistId,
    List<CloudPlaylistItemRef> items,
  ) => db.transaction(() async {
    final playlist = await (db.select(
      db.playlistTable,
    )..where((t) => t.id.equals(playlistId))).getSingleOrNull();
    if (playlist == null) return;
    // Songs the user put here that the server does not know yet: in the view
    // but never mirrored from the server, and not in the new server list.
    final oldMirror =
        (await (db.select(
              db.cloudPlaylistItemTable,
            )..where((t) => t.playlistId.equals(playlistId))).get())
            .map((row) => row.trackId)
            .toSet();
    final oldView =
        (await (db.select(db.playlistTrackTable)
                  ..where((t) => t.playlistId.equals(playlistId))
                  ..orderBy([(t) => OrderingTerm.asc(t.position)]))
                .get())
            .map((row) => row.trackId)
            .toList();
    final serverTracks = items.map((item) => item.trackId).toSet();
    final unsynced = <(int, String)>[
      for (var i = 0; i < oldView.length; i++)
        if (!oldMirror.contains(oldView[i]) &&
            !serverTracks.contains(oldView[i]))
          (i, oldView[i]),
    ];
    await (db.delete(
      db.cloudPlaylistItemTable,
    )..where((t) => t.playlistId.equals(playlistId))).go();
    final ordered = [...items]
      ..sort((a, b) => a.position.compareTo(b.position));
    for (final item in ordered) {
      await db
          .into(db.cloudPlaylistItemTable)
          .insertOnConflictUpdate(
            CloudPlaylistItemTableCompanion.insert(
              itemId: item.itemId,
              playlistId: playlistId,
              trackId: item.trackId,
              position: item.position,
            ),
          );
    }
    final known =
        (await (db.selectOnly(db.trackTable)
                  ..addColumns([db.trackTable.id])
                  ..where(
                    db.trackTable.id.isIn(
                      ordered.map((i) => i.trackId).toSet(),
                    ),
                  ))
                .get())
            .map((row) => row.read(db.trackTable.id)!)
            .toSet();
    await (db.delete(
      db.playlistTrackTable,
    )..where((t) => t.playlistId.equals(playlistId))).go();
    final seen = <String>{};
    final projected = <String>[];
    for (final item in ordered) {
      if (!known.contains(item.trackId) || !seen.add(item.trackId)) continue;
      projected.add(item.trackId);
    }
    for (final (index, trackId) in unsynced) {
      if (seen.add(trackId)) {
        projected.insert(index.clamp(0, projected.length), trackId);
      }
    }
    for (var position = 0; position < projected.length; position++) {
      await db
          .into(db.playlistTrackTable)
          .insert(
            PlaylistTrackTableCompanion.insert(
              playlistId: playlistId,
              trackId: projected[position],
              position: position,
            ),
          );
    }
    await (db.update(db.playlistTable)..where((t) => t.id.equals(playlistId)))
        .write(PlaylistTableCompanion(revision: Value(playlist.revision + 1)));
  });

  /// Playlists that exist only on this device, with their ordered tracks.
  Future<List<({String id, String name, List<String> trackIds})>>
  localOnlyPlaylists() async {
    final cloud = (await db.select(db.cloudPlaylistTable).get())
        .map((row) => row.playlistId)
        .toSet();
    final result = <({String id, String name, List<String> trackIds})>[];
    for (final playlist in await db.select(db.playlistTable).get()) {
      if (cloud.contains(playlist.id)) continue;
      final rows =
          await (db.select(db.playlistTrackTable)
                ..where((t) => t.playlistId.equals(playlist.id))
                ..orderBy([(t) => OrderingTerm.asc(t.position)]))
              .get();
      result.add((
        id: playlist.id,
        name: playlist.name,
        trackIds: [for (final row in rows) row.trackId],
      ));
    }
    return result;
  }

  /// Re-keys a device-only playlist (e.g. `soundcloud:artist:...`) to a valid
  /// UUIDv7 [newId] while preserving all metadata, tracks, and archive/cleanup
  /// links so [CloudPlaylistSync] can promote it to the server.
  Future<void> rekeyLocalPlaylist(String oldId, String newId) =>
      _runInTransaction(() async {
        if (oldId == newId) return;
        final existing = await (db.select(
          db.playlistTable,
        )..where((t) => t.id.equals(oldId))).getSingleOrNull();
        if (existing == null) return;
        await db.into(db.playlistTable).insert(
          PlaylistTableCompanion.insert(
            id: newId,
            name: existing.name,
            createdAt: existing.createdAt,
            description: Value(existing.description),
            imageUrl: Value(existing.imageUrl),
            revision: Value(existing.revision + 1),
          ),
        );
        await (db.update(
          db.playlistTrackTable,
        )..where((t) => t.playlistId.equals(oldId))).write(
          PlaylistTrackTableCompanion(playlistId: Value(newId)),
        );
        await (db.update(
          db.archivedPlaylistTrackTable,
        )..where((t) => t.playlistId.equals(oldId))).write(
          ArchivedPlaylistTrackTableCompanion(playlistId: Value(newId)),
        );
        await (db.update(
          db.playlistCleanupDismissalTable,
        )..where((t) => t.playlistId.equals(oldId))).write(
          PlaylistCleanupDismissalTableCompanion(playlistId: Value(newId)),
        );
        await (db.delete(
          db.playlistTable,
        )..where((t) => t.id.equals(oldId))).go();
      });

  /// Which of [trackIds] are cloud tracks.
  Future<Set<String>> cloudTrackIdsAmong(Iterable<String> trackIds) async {
    final ids = trackIds.toSet();
    if (ids.isEmpty) return const {};
    final rows =
        await (db.selectOnly(db.trackTable)
              ..addColumns([db.trackTable.id])
              ..where(
                db.trackTable.id.isIn(ids) &
                    db.trackTable.sourceType.equals(_sourceType),
              ))
            .get();
    return {for (final row in rows) row.read(db.trackTable.id)!};
  }

  /// Tracks of a cloud playlist shown on this device but not on the server.
  /// Empty for device-only playlists.
  Future<List<String>> unsyncedPlaylistTracks(String playlistId) async {
    if (!await isCloudPlaylist(playlistId)) return const [];
    final mirror =
        (await (db.select(
              db.cloudPlaylistItemTable,
            )..where((t) => t.playlistId.equals(playlistId))).get())
            .map((row) => row.trackId)
            .toSet();
    final rows =
        await (db.select(db.playlistTrackTable)
              ..where((t) => t.playlistId.equals(playlistId))
              ..orderBy([(t) => OrderingTerm.asc(t.position)]))
            .get();
    return [
      for (final row in rows)
        if (!mirror.contains(row.trackId)) row.trackId,
    ];
  }

  /// Cloud playlists holding tracks that are in the cloud library by now but
  /// were not added to the playlist on the server yet (they were local when
  /// put in the playlist).
  Future<Map<String, List<String>>> cloudPlaylistsAwaitingTracks() async {
    final result = <String, List<String>>{};
    for (final marker in await db.select(db.cloudPlaylistTable).get()) {
      final pending = await unsyncedPlaylistTracks(marker.playlistId);
      final cloud = await cloudTrackIdsAmong(pending);
      final ready = [
        for (final id in pending)
          if (cloud.contains(id)) id,
      ];
      if (ready.isNotEmpty) result[marker.playlistId] = ready;
    }
    return result;
  }

  /// Applies a REST `PlaylistDetail` (create/rename/reorder response).
  Future<void> applyPlaylistDetail(CloudPlaylist playlist) =>
      db.transaction(() async {
        await _upsertPlaylist(
          playlist.id,
          name: playlist.name,
          createdAt: playlist.createdAt,
          updatedAt: playlist.updatedAt,
        );
        await replacePlaylistItems(playlist.id, [
          for (final item in playlist.items)
            CloudPlaylistItemRef(
              itemId: item.id,
              trackId: item.trackId,
              position: item.position,
            ),
        ]);
      });

  Future<bool> isCloudPlaylist(String playlistId) async =>
      await (db.select(
        db.cloudPlaylistTable,
      )..where((t) => t.playlistId.equals(playlistId))).getSingleOrNull() !=
      null;

  Future<List<CloudPlaylistItemRef>> playlistItems(String playlistId) async {
    final rows =
        await (db.select(db.cloudPlaylistItemTable)
              ..where((t) => t.playlistId.equals(playlistId))
              ..orderBy([(t) => OrderingTerm.asc(t.position)]))
            .get();
    return [
      for (final row in rows)
        CloudPlaylistItemRef(
          itemId: row.itemId,
          trackId: row.trackId,
          position: row.position,
        ),
    ];
  }

  // ── Unified Library (sync-ext.v1) ────────────────────────────────────────

  /// Shows an item the server just answered with, before the sync event for
  /// it arrives (which then finds the same row).
  Future<void> applyExternalItem(ExternalItem item) => _upsertExternal(
    LibraryExternalUpsertSyncEvent(
      id: null,
      entityId: item.id,
      itemId: item.id,
      provider: item.provider,
      providerTrackId: item.providerTrackId,
      title: item.title,
      artistName: item.artistName,
      albumTitle: item.albumTitle,
      durationMs: item.durationMs,
      artworkUrl: item.artworkUrl,
      favorite: item.favorite,
      addedAt: item.addedAt,
      updatedAt: item.updatedAt,
    ),
  );

  Future<void> removeExternalItem(String itemId) => _deleteExternal(itemId);

  /// Replaces both lists of a playlist from the typed `GET .../refs` answer.
  Future<void> applyPlaylistRefs(PlaylistRefs refs) =>
      replacePlaylistEntries(refs.playlistId, [
        for (final e in refs.items)
          switch (e.ref) {
            TrackItemRef(:final trackId) => CloudPlaylistEntryRef(
              itemId: e.id,
              position: e.position,
              trackId: trackId,
            ),
            ExternalLibraryRef(:final externalItemId) => CloudPlaylistEntryRef(
              itemId: e.id,
              position: e.position,
              externalItemId: externalItemId,
            ),
          },
      ]);

  Future<void> _upsertExternal(LibraryExternalUpsertSyncEvent event) =>
      db.transaction(() async {
        // One row per provider song: a different id for the same song (the
        // item was deleted and saved again) replaces the old row.
        await (db.delete(db.externalLibraryItemTable)..where(
              (t) =>
                  t.provider.equals(event.provider) &
                  t.providerTrackId.equals(event.providerTrackId) &
                  t.itemId.equals(event.itemId).not(),
            ))
            .go();
        await db
            .into(db.externalLibraryItemTable)
            .insertOnConflictUpdate(
              ExternalLibraryItemTableCompanion(
                itemId: Value(event.itemId),
                provider: Value(event.provider),
                providerTrackId: Value(event.providerTrackId),
                title: Value(event.title),
                artistName: Value(event.artistName),
                albumTitle: Value(event.albumTitle),
                durationMs: Value(event.durationMs),
                artworkUrl: Value(event.artworkUrl),
                favorite: Value(event.favorite),
                addedAt: Value(event.addedAt),
                updatedAt: Value(event.updatedAt),
              ),
            );
      });

  Future<void> _deleteExternal(String itemId) =>
      db.transaction(() => _deleteExternalRows([itemId]));

  /// Playlist entries that point at a deleted item stay (shown as
  /// unavailable) until the server's `playlist.items` says otherwise.
  Future<void> _deleteExternalRows(List<String> itemIds) async {
    await (db.delete(
      db.externalLibraryItemTable,
    )..where((t) => t.itemId.isIn(itemIds))).go();
    await (db.delete(
      db.externalPlayEventTable,
    )..where((t) => t.externalItemId.isIn(itemIds))).go();
  }

  Future<void> _appendExternalHistory(ExternalHistoryAppendSyncEvent event) =>
      db.transaction(() async {
        await db
            .into(db.externalPlayEventTable)
            .insert(
              ExternalPlayEventTableCompanion.insert(
                eventId: event.eventId,
                externalItemId: event.externalItemId,
                playedAt: event.playedAt,
                listenedMs: event.listenedMs,
              ),
              mode: InsertMode.insertOrIgnore,
            );
        await (db.update(
          db.externalLibraryItemTable,
        )..where((t) => t.itemId.equals(event.externalItemId))).write(
          ExternalLibraryItemTableCompanion(
            playCount: Value(event.playCount),
            lastPlayedAt: Value(event.lastPlayedAt),
          ),
        );
      });

  /// Replaces the whole typed list of a cloud playlist: track entries go the
  /// existing way (mirror + projection), external entries into their own
  /// table. Both belong to one server list, so they change together.
  Future<void> replacePlaylistEntries(
    String playlistId,
    List<CloudPlaylistEntryRef> entries,
  ) => db.transaction(() async {
    await replacePlaylistItems(playlistId, [
      for (final e in entries)
        if (!e.isExternal)
          CloudPlaylistItemRef(
            itemId: e.itemId,
            trackId: e.trackId!,
            position: e.position,
          ),
    ]);
    final playlist = await (db.select(
      db.playlistTable,
    )..where((t) => t.id.equals(playlistId))).getSingleOrNull();
    if (playlist == null) return; // replacePlaylistItems ignored it too
    await (db.delete(
      db.cloudPlaylistExternalItemTable,
    )..where((t) => t.playlistId.equals(playlistId))).go();
    for (final e in entries.where((e) => e.isExternal)) {
      await db
          .into(db.cloudPlaylistExternalItemTable)
          .insertOnConflictUpdate(
            CloudPlaylistExternalItemTableCompanion.insert(
              itemId: e.itemId,
              playlistId: playlistId,
              externalItemId: e.externalItemId!,
              position: e.position,
            ),
          );
    }
  });

  /// The full ordered server list of a cloud playlist, tracks and external
  /// items together (duplicates kept).
  Future<List<CloudPlaylistEntryRef>> playlistEntries(String playlistId) async {
    final tracks = await playlistItems(playlistId);
    final externals = await (db.select(
      db.cloudPlaylistExternalItemTable,
    )..where((t) => t.playlistId.equals(playlistId))).get();
    return [
      for (final t in tracks)
        CloudPlaylistEntryRef(
          itemId: t.itemId,
          position: t.position,
          trackId: t.trackId,
        ),
      for (final e in externals)
        CloudPlaylistEntryRef(
          itemId: e.itemId,
          position: e.position,
          externalItemId: e.externalItemId,
        ),
    ]..sort((a, b) => a.position.compareTo(b.position));
  }

  /// The mixed list of [playlistId], kept up to date: every entry in server
  /// order (duplicates kept) with the saved song an external entry points at,
  /// or null when that song was removed from the Library (the entry then
  /// shows as unavailable instead of disappearing).
  Stream<List<MixedPlaylistEntry>> watchMixedPlaylist(String playlistId) => db
      .customSelect(
        'SELECT 1',
        readsFrom: {
          db.cloudPlaylistItemTable,
          db.cloudPlaylistExternalItemTable,
          db.externalLibraryItemTable,
        },
      )
      .watch()
      .asyncMap((_) async {
        final entries = await playlistEntries(playlistId);
        final saved = {
          for (final r in await db.select(db.externalLibraryItemTable).get())
            r.itemId: r,
        };
        return [
          for (final e in entries)
            MixedPlaylistEntry(
              ref: e,
              external: switch (saved[e.externalItemId]) {
                final r? => ExternalItem(
                  id: r.itemId,
                  provider: r.provider,
                  providerTrackId: r.providerTrackId,
                  title: r.title,
                  artistName: r.artistName,
                  albumTitle: r.albumTitle,
                  durationMs: r.durationMs,
                  artworkUrl: r.artworkUrl,
                  favorite: r.favorite,
                  addedAt: r.addedAt,
                  updatedAt: r.updatedAt,
                ),
                null => null,
              },
            ),
        ];
      });

  /// Positions of every entry of [playlistId] follow [orderedItemIds] (the
  /// full mixed order that was just sent to the server).
  Future<void> setEntryPositions(
    String playlistId,
    List<String> orderedItemIds,
  ) => db.transaction(() async {
    for (var position = 0; position < orderedItemIds.length; position++) {
      final id = orderedItemIds[position];
      await (db.update(db.cloudPlaylistItemTable)..where(
            (t) => t.itemId.equals(id) & t.playlistId.equals(playlistId),
          ))
          .write(CloudPlaylistItemTableCompanion(position: Value(position)));
      await (db.update(db.cloudPlaylistExternalItemTable)..where(
            (t) => t.itemId.equals(id) & t.playlistId.equals(playlistId),
          ))
          .write(
            CloudPlaylistExternalItemTableCompanion(position: Value(position)),
          );
    }
  });

  /// Forgets everything that only the capable sync view carries (external
  /// items, their playlist entries and plays). Used when the account falls
  /// back to the legacy view; tracks, local files and Waves are not touched.
  Future<void> clearExternalProjection() => db.transaction(() async {
    await db.delete(db.externalLibraryItemTable).go();
    await db.delete(db.cloudPlaylistExternalItemTable).go();
    await db.delete(db.externalPlayEventTable).go();
  });

  /// Saved external items, newest first.
  Stream<List<ExternalLibraryItemTableData>> watchExternalItems() => (db.select(
    db.externalLibraryItemTable,
  )..orderBy([(t) => OrderingTerm.desc(t.addedAt)])).watch();

  /// Looks up a saved external library item id by provider identity.
  Future<String?> findExternalItemId(
    String provider,
    String providerTrackId,
  ) async {
    final row =
        await (db.select(db.externalLibraryItemTable)..where(
              (t) =>
                  t.provider.equals(provider) &
                  t.providerTrackId.equals(providerTrackId),
            ))
            .getSingleOrNull();
    return row?.itemId;
  }

  // ── History ──────────────────────────────────────────────────────────────

  /// Idempotent by `event_id`: a play recorded locally with the same id is not
  /// counted twice.
  Future<void> _appendHistory(HistoryAppendSyncEvent event) async {
    final track = await (db.select(
      db.trackTable,
    )..where((t) => t.id.equals(event.trackId))).getSingleOrNull();
    final artist = await _artistName(event.trackId);
    await db
        .into(db.listeningSummaryTable)
        .insert(
          ListeningSummaryTableCompanion.insert(
            id: event.eventId,
            trackId: event.trackId,
            trackTitle: track?.title ?? '',
            artistName: artist,
            sourceType: _sourceType,
            listenedDurationMilliseconds: event.listenedMs,
            playedAt: event.playedAt,
          ),
          mode: InsertMode.insertOrIgnore,
        );
    await (db.update(
      db.cloudLibraryItemTable,
    )..where((t) => t.trackId.equals(event.trackId))).write(
      CloudLibraryItemTableCompanion(
        playCount: Value(event.playCount),
        lastPlayedAt: Value(event.lastPlayedAt),
      ),
    );
  }

  // ── Uploads / migration ──────────────────────────────────────────────────

  /// Writes a zero-upload claimed `CloudLibraryItem` and stamps its provider
  /// identity so Search / Album / Artist rows recognize it immediately.
  Future<void> upsertClaimedProviderItem(
    CloudLibraryItem item, {
    required String provider,
    required String providerTrackId,
    String? providerUrl,
    String? fallbackArtworkUrl,
  }) => db.transaction(() async {
    await upsertLibraryItem(item);
    await (db.update(db.trackTable)..where((t) => t.id.equals(item.id))).write(
      TrackTableCompanion(
        contentIdentity: Value('$provider:$providerTrackId'),
        mediaSourceType: Value(provider),
        mediaSourceId: Value(providerTrackId),
        mediaSourceUri: providerUrl == null
            ? const Value.absent()
            : Value(providerUrl),
        imageUrl: !item.hasArtwork && fallbackArtworkUrl != null
            ? Value(fallbackArtworkUrl)
            : const Value.absent(),
      ),
    );
  });

  /// Makes a just-uploaded track visible immediately (201 = imported). The
  /// original file stays where it is and is played locally while present.
  Future<void> insertUploadedTrack(
    CloudTrack track, {
    String? localAudioPath,
    String? localArtworkPath,
    String? contentIdentity,
    String? mediaSourceType,
    String? mediaSourceId,
    String? mediaSourceUri,
    String? fallbackArtworkUrl,
    bool skipLocalDedupLookup = false,
  }) => db.transaction(() async {
    final exists = await (db.select(
      db.trackTable,
    )..where((t) => t.id.equals(track.id))).getSingleOrNull();
    final isAlreadyCloud =
        exists != null && exists.sourceType == SourceType.owlsonic.name;
    if (!isAlreadyCloud) {
      await upsertLibraryItem(
        CloudLibraryItem(
          id: track.id,
          title: track.title,
          artistName: track.artistName,
          albumTitle: track.albumTitle,
          albumArtist: null,
          trackNumber: null,
          discNumber: null,
          year: null,
          genres: const [],
          duration: track.duration,
          hasArtwork: track.hasArtwork,
          analysisStatus: CloudAnalysisStatus.pending,
          customTitle: null,
          customArtistName: null,
          customAlbumTitle: null,
          addedAt: track.addedAt,
          updatedAt: track.addedAt,
          favorite: exists != null && exists.likeLevel > 0,
          customValence: null,
          customArousal: null,
          playCount: 0,
          lastPlayedAt: null,
        ),
        skipLocalDedupLookup: skipLocalDedupLookup,
      );
    }
    await (db.update(db.trackTable)..where((t) => t.id.equals(track.id))).write(
      TrackTableCompanion(
        pathToFile: localAudioPath == null
            ? const Value.absent()
            : Value(localAudioPath),
        imageUrl: localArtworkPath != null
            ? Value(localArtworkPath)
            : (!track.hasArtwork && fallbackArtworkUrl != null
                  ? Value(fallbackArtworkUrl)
                  : const Value.absent()),
        contentIdentity: contentIdentity == null
            ? const Value.absent()
            : Value(contentIdentity),
        mediaSourceType: mediaSourceType == null
            ? const Value.absent()
            : Value(mediaSourceType),
        mediaSourceId: mediaSourceId == null
            ? const Value.absent()
            : Value(mediaSourceId),
        mediaSourceUri: mediaSourceUri == null
            ? const Value.absent()
            : Value(mediaSourceUri),
      ),
    );
  });

  /// Re-keys a migrated local-only track to its new cloud id. Playlists,
  /// history, ingestion jobs, lyrics, personal mood, Waves and the playback
  /// queue follow the new id. When [keepLocalAudio] is false, the local audio
  /// path is dropped and the app-managed downloaded file is removed after the
  /// transaction commits so cloud-only imports do not fill local disk space.
  Future<void> adoptMigratedTrack({
    required String localTrackId,
    required CloudTrack uploaded,
    bool keepLocalAudio = true,
  }) async {
    var rekeyed = false;
    String? evictAudioPath;
    await db.transaction(() async {
      final old = await (db.select(
        db.trackTable,
      )..where((t) => t.id.equals(localTrackId))).getSingleOrNull();
      final shouldEvict =
          !keepLocalAudio &&
          old?.pathToFile != null &&
          _isAppManagedDownload(old!.pathToFile!);
      if (shouldEvict) {
        evictAudioPath = old.pathToFile;
      }
      await insertUploadedTrack(
        uploaded,
        localAudioPath: shouldEvict ? null : old?.pathToFile,
        localArtworkPath: shouldEvict ? null : old?.imageUrl,
        contentIdentity: old?.contentIdentity,
        skipLocalDedupLookup: true,
      );
      if (old == null || localTrackId == uploaded.id) return;

      if (old.likeLevel != 0) {
        final target = await (db.select(
          db.trackTable,
        )..where((t) => t.id.equals(uploaded.id))).getSingleOrNull();
        if (target != null && target.likeLevel == 0) {
          await (db.update(db.trackTable)
                ..where((t) => t.id.equals(uploaded.id)))
              .write(TrackTableCompanion(likeLevel: Value(old.likeLevel)));
        }
      }

      await _rekeyReferencesInTransaction(
        oldId: localTrackId,
        newId: uploaded.id,
      );
      await _deleteTrackRows([localTrackId], notifyDeleted: false);
      rekeyed = true;
    });
    if (evictAudioPath != null) {
      try {
        final file = File(evictAudioPath!);
        if (await file.exists()) await file.delete();
      } catch (_) {
        // Best-effort cleanup; the DB row already points to cloud streaming.
      }
    }
    if (rekeyed && !_rekeyedTracks.isClosed) {
      _rekeyedTracks.add((oldId: localTrackId, newId: uploaded.id));
    }
  }

  static bool _isAppManagedDownload(String path) {
    final normalized = path.replaceAll('\\', '/').toLowerCase();
    return normalized.contains('/application support/') ||
        normalized.contains('/app_flutter/') ||
        normalized.contains('/data/documents/') ||
        normalized.contains('/documents/tracks/') ||
        normalized.contains('/owlsonic/tracks/') ||
        normalized.contains('/openmusic/tracks/') ||
        normalized.contains('/caches/');
  }

  static ({int trackCount, int totalBytes}) _statPathsSync(List<String> paths) {
    var count = 0;
    var bytes = 0;
    for (final path in paths) {
      final file = File(path);
      if (file.existsSync()) {
        count++;
        try {
          bytes += file.lengthSync();
        } catch (_) {}
      }
    }
    return (trackCount: count, totalBytes: bytes);
  }

  /// Counts cloud-backed tracks that currently also have a local audio file on
  /// this device and sums their disk size in bytes.
  Future<({int trackCount, int totalBytes})> downloadedCloudAudioStats() async {
    final rows =
        await (db.selectOnly(db.trackTable)
              ..addColumns([db.trackTable.id, db.trackTable.pathToFile])
              ..where(
                db.trackTable.sourceType.equals(_sourceType) &
                    db.trackTable.pathToFile.isNotNull(),
              ))
            .get();
    final managedPaths = <String>[];
    for (final row in rows) {
      final path = row.read(db.trackTable.pathToFile);
      if (path != null && path.isNotEmpty && _isAppManagedDownload(path)) {
        managedPaths.add(path);
      }
    }
    if (managedPaths.isEmpty) return (trackCount: 0, totalBytes: 0);
    return Isolate.run(() => _statPathsSync(managedPaths));
  }

  /// Deletes ONLY app-managed local audio files for tracks already stored in
  /// OwlSonic Cloud (`sourceType == owlsonicCloud`), clearing `pathToFile` so
  /// those tracks keep playing via cloud streaming without touching the server.
  Future<({int tracksFreed, int bytesFreed})> clearDownloadedCloudAudio() async {
    final rows =
        await (db.selectOnly(db.trackTable)
              ..addColumns([db.trackTable.id, db.trackTable.pathToFile])
              ..where(
                db.trackTable.sourceType.equals(_sourceType) &
                    db.trackTable.pathToFile.isNotNull(),
              ))
            .get();

    final toClear = <({String id, String path})>[];
    for (final row in rows) {
      final id = row.read(db.trackTable.id);
      final path = row.read(db.trackTable.pathToFile);
      if (id == null ||
          path == null ||
          path.isEmpty ||
          !_isAppManagedDownload(path)) {
        continue;
      }
      toClear.add((id: id, path: path));
    }
    if (toClear.isEmpty) return (tracksFreed: 0, bytesFreed: 0);

    await db.transaction(() async {
      for (final chunk in _chunks([for (final item in toClear) item.id])) {
        await (db.update(db.trackTable)..where((t) => t.id.isIn(chunk))).write(
          const TrackTableCompanion(pathToFile: Value(null)),
        );
      }
    });

    var freedBytes = 0;
    for (final item in toClear) {
      try {
        final file = File(item.path);
        if (await file.exists()) {
          freedBytes += await file.length();
          await file.delete();
        }
      } catch (_) {}
    }
    return (tracksFreed: toClear.length, bytesFreed: freedBytes);
  }

  /// Merges [duplicateTrackId] (either a redundant cloud track or a local-only
  /// duplicate) into [winnerTrackId], preserving local audio/artwork paths,
  /// content identity, likes, playlists, lyrics, history, queue and Waves, and
  /// removing [duplicateTrackId] without touching any files on disk.
  Future<bool> mergeTrackIntoWinner({
    required String duplicateTrackId,
    required String winnerTrackId,
  }) async {
    if (duplicateTrackId == winnerTrackId) return false;
    var merged = false;
    await _runInTransaction(() async {
      final duplicate = await (db.select(
        db.trackTable,
      )..where((t) => t.id.equals(duplicateTrackId))).getSingleOrNull();
      final winner = await (db.select(
        db.trackTable,
      )..where((t) => t.id.equals(winnerTrackId))).getSingleOrNull();
      if (duplicate == null || winner == null) return;

      final takePath = winner.pathToFile == null && duplicate.pathToFile != null
          ? duplicate.pathToFile
          : null;
      final winnerHasLocalArt =
          winner.imageUrl != null &&
          cloudArtworkTrackId(winner.imageUrl) == null;
      final dupHasLocalArt =
          duplicate.imageUrl != null &&
          cloudArtworkTrackId(duplicate.imageUrl) == null;
      final takeArtwork = !winnerHasLocalArt && dupHasLocalArt
          ? duplicate.imageUrl
          : (winner.imageUrl == null ? duplicate.imageUrl : null);
      final takeIdentity =
          winner.contentIdentity == null && duplicate.contentIdentity != null
          ? duplicate.contentIdentity
          : null;
      final takeLike = winner.likeLevel == 0 && duplicate.likeLevel != 0
          ? duplicate.likeLevel
          : null;

      if (takePath != null ||
          takeArtwork != null ||
          takeIdentity != null ||
          takeLike != null) {
        await (db.update(
          db.trackTable,
        )..where((t) => t.id.equals(winnerTrackId))).write(
          TrackTableCompanion(
            pathToFile: takePath == null
                ? const Value.absent()
                : Value(takePath),
            imageUrl: takeArtwork == null
                ? const Value.absent()
                : Value(takeArtwork),
            contentIdentity: takeIdentity == null
                ? const Value.absent()
                : Value(takeIdentity),
            likeLevel: takeLike == null
                ? const Value.absent()
                : Value(takeLike),
          ),
        );
      }

      await _rekeyReferencesInTransaction(
        oldId: duplicateTrackId,
        newId: winnerTrackId,
      );
      await (db.delete(
        db.cloudPlaylistItemTable,
      )..where((t) => t.trackId.equals(duplicateTrackId))).go();
      await _deleteTrackRows([duplicateTrackId], notifyDeleted: true);
      merged = true;
    });
    if (merged && !_rekeyedTracks.isClosed) {
      _rekeyedTracks.add((oldId: duplicateTrackId, newId: winnerTrackId));
    }
    return merged;
  }

  Future<void> _rekeyReferencesInTransaction({
    required String oldId,
    required String newId,
  }) async {
    await _rekeyPlaylistTracks(oldId, newId);
    await _rekeyIngestionJobs(oldId, newId);
    await _rekeyLyrics(oldId, newId);
    await _rekeyPersonalMood(oldId, newId);

    await (db.update(db.listeningSummaryTable)
          ..where((t) => t.trackId.equals(oldId)))
        .write(ListeningSummaryTableCompanion(trackId: Value(newId)));
    await (db.update(db.listeningCheckpointTable)
          ..where((t) => t.trackId.equals(oldId)))
        .write(ListeningCheckpointTableCompanion(trackId: Value(newId)));
    await (db.update(db.listeningEventTable)
          ..where((t) => t.trackId.equals(oldId)))
        .write(ListeningEventTableCompanion(trackId: Value(newId)));
    await (db.update(db.listeningEventTable)
          ..where((t) => t.previousTrackId.equals(oldId)))
        .write(ListeningEventTableCompanion(previousTrackId: Value(newId)));
    await (db.update(db.playbackQueueItemTable)
          ..where((t) => t.trackId.equals(oldId)))
        .write(PlaybackQueueItemTableCompanion(trackId: Value(newId)));
    await (db.update(db.playbackSessionTable)
          ..where((t) => t.currentTrackId.equals(oldId)))
        .write(PlaybackSessionTableCompanion(currentTrackId: Value(newId)));
    await _rekeyWaveSessions(oldId, newId);
  }

  Future<TrackTableData?> _findMatchingLocalTrackForCloudItem(
    CloudLibraryItem item,
  ) async {
    // 1. Exact upload record mapping (`track_id == item.id -> source_track_id`).
    final uploadRow =
        await (db.select(db.cloudUploadTable)
              ..where(
                (t) => t.trackId.equals(item.id) & t.sourceTrackId.isNotNull(),
              )
              ..limit(1))
            .getSingleOrNull();
    if (uploadRow?.sourceTrackId != null) {
      final bySource =
          await (db.select(db.trackTable)..where(
                (t) =>
                    t.id.equals(uploadRow!.sourceTrackId!) &
                    t.sourceType.equals(_sourceType).not(),
              ))
              .getSingleOrNull();
      if (bySource != null) return bySource;
    }

    // 2. Match non-cloud tracks by normalized title + artist + duration (±2.5s),
    //    filtering by lower/trimmed title inside SQLite instead of transferring
    //    every local track row across the isolate boundary.
    final rawTarget = (item.customTitle ?? item.title).trim();
    final rawCanonical = item.title.trim();
    final targetTitle = _normDedupKey(rawTarget);
    final canonicalTitle = _normDedupKey(rawCanonical);
    if (targetTitle.isEmpty && canonicalTitle.isEmpty) return null;
    final targetArtist = _normDedupKey(
      item.customArtistName ?? item.artistName ?? '',
    );
    final canonicalArtist = _normDedupKey(item.artistName ?? '');
    final targetDurationMs = item.duration.inMilliseconds;

    final rawLowerSet = <String>{
      if (rawTarget.isNotEmpty) rawTarget.toLowerCase(),
      if (rawCanonical.isNotEmpty) rawCanonical.toLowerCase(),
      if (targetTitle.isNotEmpty) targetTitle,
      if (canonicalTitle.isNotEmpty) canonicalTitle,
    };
    final localCandidates =
        await (db.select(db.trackTable)..where(
              (t) =>
                  t.sourceType.equals(_sourceType).not() &
                  t.title.lower().trim().isIn(rawLowerSet),
            ))
            .get();
    for (final candidate in localCandidates) {
      final candTitle = _normDedupKey(candidate.title);
      if (candTitle.isEmpty ||
          (candTitle != targetTitle && candTitle != canonicalTitle)) {
        continue;
      }
      if (targetDurationMs > 0 && (candidate.durationMs ?? 0) > 0) {
        if ((targetDurationMs - candidate.durationMs!).abs() > 2500) {
          continue;
        }
      }
      final candArtist = _normDedupKey(await _artistName(candidate.id));
      final artistMatches =
          (targetArtist.isEmpty && canonicalArtist.isEmpty) ||
          candArtist == targetArtist ||
          candArtist == canonicalArtist;
      if (artistMatches) {
        return candidate;
      }
    }
    return null;
  }

  static final _wsDedupRegex = RegExp(r'\s+');

  static String _normDedupKey(String value) =>
      value.toLowerCase().replaceAll(_wsDedupRegex, ' ').trim();

  Future<void> _rekeyPlaylistTracks(String oldId, String newId) async {
    final rows = await (db.select(
      db.playlistTrackTable,
    )..where((t) => t.trackId.equals(oldId))).get();
    for (final row in rows) {
      final conflict =
          await (db.select(db.playlistTrackTable)..where(
                (t) =>
                    t.playlistId.equals(row.playlistId) &
                    t.trackId.equals(newId),
              ))
              .getSingleOrNull();
      if (conflict == null) {
        await (db.update(db.playlistTrackTable)..where(
              (t) =>
                  t.playlistId.equals(row.playlistId) & t.trackId.equals(oldId),
            ))
            .write(PlaylistTrackTableCompanion(trackId: Value(newId)));
        continue;
      }
      // `newId` is already present in this playlist (e.g. from sync): remove
      // `oldId` and compact positions so UNIQUE(playlist_id, position) holds.
      final ordered =
          (await (db.select(db.playlistTrackTable)
                    ..where((t) => t.playlistId.equals(row.playlistId))
                    ..orderBy([(t) => OrderingTerm.asc(t.position)]))
                  .get())
              .where((r) => r.trackId != oldId)
              .map((r) => r.trackId)
              .toList();
      await (db.delete(
        db.playlistTrackTable,
      )..where((t) => t.playlistId.equals(row.playlistId))).go();
      for (var pos = 0; pos < ordered.length; pos++) {
        await db
            .into(db.playlistTrackTable)
            .insert(
              PlaylistTrackTableCompanion.insert(
                playlistId: row.playlistId,
                trackId: ordered[pos],
                position: pos,
              ),
            );
      }
    }
  }

  Future<void> _rekeyIngestionJobs(String oldId, String newId) async {
    const terminal = ['done', 'failed', 'cancelled'];
    final activeForNew =
        (await (db.select(db.audioIngestionJobTable)..where(
                  (t) => t.trackId.equals(newId) & t.state.isNotIn(terminal),
                ))
                .get())
            .map((r) => r.ownerKey)
            .toSet();
    if (activeForNew.isNotEmpty) {
      await (db.delete(db.audioIngestionJobTable)..where(
            (t) =>
                t.trackId.equals(oldId) &
                t.state.isNotIn(terminal) &
                t.ownerKey.isIn(activeForNew),
          ))
          .go();
    }
    await (db.update(db.audioIngestionJobTable)
          ..where((t) => t.trackId.equals(oldId)))
        .write(AudioIngestionJobTableCompanion(trackId: Value(newId)));
  }

  Future<void> _rekeyLyrics(String oldId, String newId) async {
    final oldLyrics = await (db.select(
      db.trackLyricsTable,
    )..where((t) => t.trackId.equals(oldId))).getSingleOrNull();
    final newLyrics = await (db.select(
      db.trackLyricsTable,
    )..where((t) => t.trackId.equals(newId))).getSingleOrNull();

    if (oldLyrics != null && newLyrics == null) {
      await (db.delete(
        db.lyricsResolutionTaskTable,
      )..where((t) => t.trackId.equals(newId))).go();
      await (db.delete(
        db.lyricsResolutionStateTable,
      )..where((t) => t.trackId.equals(newId))).go();
    }

    if (newLyrics != null) {
      await (db.delete(
        db.trackLyricsTable,
      )..where((t) => t.trackId.equals(oldId))).go();
    } else {
      await (db.update(db.trackLyricsTable)
            ..where((t) => t.trackId.equals(oldId)))
          .write(TrackLyricsTableCompanion(trackId: Value(newId)));
    }

    final existingState = await (db.select(
      db.lyricsResolutionStateTable,
    )..where((t) => t.trackId.equals(newId))).getSingleOrNull();
    if (existingState != null) {
      await (db.delete(
        db.lyricsResolutionStateTable,
      )..where((t) => t.trackId.equals(oldId))).go();
    } else {
      await (db.update(db.lyricsResolutionStateTable)
            ..where((t) => t.trackId.equals(oldId)))
          .write(LyricsResolutionStateTableCompanion(trackId: Value(newId)));
    }

    final existingTask = await (db.select(
      db.lyricsResolutionTaskTable,
    )..where((t) => t.trackId.equals(newId))).getSingleOrNull();
    if (existingTask != null) {
      await (db.delete(
        db.lyricsResolutionTaskTable,
      )..where((t) => t.trackId.equals(oldId))).go();
    } else {
      await (db.update(db.lyricsResolutionTaskTable)
            ..where((t) => t.trackId.equals(oldId)))
          .write(LyricsResolutionTaskTableCompanion(trackId: Value(newId)));
    }
  }

  Future<void> _rekeyPersonalMood(String oldId, String newId) async {
    final existing = await (db.select(
      db.personalMoodAdjustmentTable,
    )..where((t) => t.trackId.equals(newId))).getSingleOrNull();
    if (existing != null) {
      await (db.delete(
        db.personalMoodAdjustmentTable,
      )..where((t) => t.trackId.equals(oldId))).go();
      return;
    }
    await (db.update(db.personalMoodAdjustmentTable)
          ..where((t) => t.trackId.equals(oldId)))
        .write(PersonalMoodAdjustmentTableCompanion(trackId: Value(newId)));
  }

  Future<void> _rekeyWaveSessions(String oldId, String newId) async {
    await (db.update(db.waveSessionTable)
          ..where((t) => t.seedTrackId.equals(oldId)))
        .write(WaveSessionTableCompanion(seedTrackId: Value(newId)));
    for (final row in await db.select(db.waveSessionTable).get()) {
      final sourceJson = _replaceJsonTrackId(row.sourceJson, oldId, newId);
      final recentJson = _replaceJsonIdList(
        row.recentTrackIdsJson,
        oldId,
        newId,
      );
      final profileJson = _replaceJsonIdList(
        row.profileTrackIdsJson,
        oldId,
        newId,
      );
      final cycleJson = _replaceJsonIdList(row.cycleTrackIdsJson, oldId, newId);
      if (sourceJson != row.sourceJson ||
          recentJson != row.recentTrackIdsJson ||
          profileJson != row.profileTrackIdsJson ||
          cycleJson != row.cycleTrackIdsJson) {
        await (db.update(
          db.waveSessionTable,
        )..where((t) => t.id.equals(row.id))).write(
          WaveSessionTableCompanion(
            sourceJson: Value(sourceJson),
            recentTrackIdsJson: Value(recentJson),
            profileTrackIdsJson: Value(profileJson),
            cycleTrackIdsJson: Value(cycleJson),
          ),
        );
      }
    }
  }

  static String _replaceJsonIdList(String raw, String oldId, String newId) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return raw;
      var changed = false;
      final updated = <Object?>[];
      for (final item in decoded) {
        if (item == oldId) {
          updated.add(newId);
          changed = true;
        } else {
          updated.add(item);
        }
      }
      return changed ? jsonEncode(updated) : raw;
    } catch (_) {
      return raw;
    }
  }

  static String _replaceJsonTrackId(String raw, String oldId, String newId) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return raw;
      var changed = false;
      final copy = Map<String, dynamic>.of(decoded);
      if (copy['trackId'] == oldId) {
        copy['trackId'] = newId;
        changed = true;
      }
      for (final key in const [
        'globalProfileTrackIds',
        'representativeTrackIds',
      ]) {
        final list = copy[key];
        if (list is List && list.contains(oldId)) {
          copy[key] = [for (final id in list) id == oldId ? newId : id];
          changed = true;
        }
      }
      return changed ? jsonEncode(copy) : raw;
    } catch (_) {
      return raw;
    }
  }

  // ── Offline copies ───────────────────────────────────────────────────────

  /// Folder (relative to the documents directory) of audio downloaded for the
  /// "offline" storage mode. Only files under it are managed copies; any other
  /// `pathToFile` of a cloud track is the user's own file and is never touched.
  static const offlineFolder = 'offline';

  /// Cloud tracks with no audio file on this device, oldest first.
  Future<List<String>> cloudTracksWithoutAudio() async {
    final rows =
        await (db.selectOnly(db.trackTable)
              ..addColumns([db.trackTable.id])
              ..where(
                db.trackTable.sourceType.equals(_sourceType) &
                    db.trackTable.pathToFile.isNull(),
              )
              ..orderBy([OrderingTerm.asc(db.trackTable.addedAt)]))
            .get();
    return [for (final row in rows) row.read(db.trackTable.id)!];
  }

  /// Cloud tracks in the library, and how many of them have audio on this
  /// device (the user's own file or an offline copy).
  Future<({int total, int onDevice})> cloudAudioCounts() async {
    final total = db.trackTable.id.count();
    final onDevice = db.trackTable.pathToFile.count();
    final row =
        await (db.selectOnly(db.trackTable)
              ..addColumns([total, onDevice])
              ..where(db.trackTable.sourceType.equals(_sourceType)))
            .getSingle();
    return (total: row.read(total) ?? 0, onDevice: row.read(onDevice) ?? 0);
  }

  /// Track id → relative path of every managed offline copy.
  Future<Map<String, String>> managedOfflineAudio() async {
    final rows =
        await (db.select(db.trackTable)..where(
              (t) =>
                  t.sourceType.equals(_sourceType) &
                  t.pathToFile.like('$offlineFolder/%'),
            ))
            .get();
    return {for (final row in rows) row.id: row.pathToFile!};
  }

  /// Points a cloud track at its downloaded copy. False when the track is gone
  /// or already has a file (the download is then not needed).
  Future<bool> attachOfflineAudio(String trackId, String relativePath) async {
    final updated =
        await (db.update(db.trackTable)
              ..where((t) => t.id.equals(trackId) & t.pathToFile.isNull()))
            .write(TrackTableCompanion(pathToFile: Value(relativePath)));
    return updated == 1;
  }

  /// Repoints a managed copy after its file was renamed. False when the track
  /// no longer points at [from].
  Future<bool> renameOfflineAudio(
    String trackId, {
    required String from,
    required String to,
  }) async {
    final updated =
        await (db.update(db.trackTable)
              ..where((t) => t.id.equals(trackId) & t.pathToFile.equals(from)))
            .write(TrackTableCompanion(pathToFile: Value(to)));
    return updated == 1;
  }

  /// Drops the managed offline copy reference; playback streams again.
  Future<void> detachOfflineAudio(String trackId) =>
      (db.update(db.trackTable)..where(
            (t) => t.id.equals(trackId) & t.pathToFile.like('$offlineFolder/%'),
          ))
          .write(const TrackTableCompanion(pathToFile: Value(null)));

  // ── Account isolation ────────────────────────────────────────────────────

  /// Removes every cloud-derived row (tracks, playlists, analysis, history of
  /// cloud tracks, upload records). Local-only tracks and all files on disk
  /// are left untouched.
  ///
  /// A cloud track backed by the user's own file on this device (an import or
  /// a migrated local track; not a managed offline copy) is not deleted: it
  /// becomes a local track again, keeping its id, file and device-only
  /// playlist entries. Only its cloud state (cloud rows, synced analysis,
  /// cloud artwork reference, personal cloud mood) is removed. Signing in to
  /// the same account later re-attaches it by id.
  ///
  /// Ids are bound in chunks: a whole library exceeds SQLite's variable limit.
  Future<void> purgeCloudData() {
    // Before the transaction is queued: a Wave write that is not already
    // ahead of it in the queue is rejected, and the player drops its Wave.
    invalidateWaveContext();
    return _purgeCloudData();
  }

  /// Clears unowned upload records (e.g. before the first confirmed owner).
  Future<void> clearCloudUploads() => db.delete(db.cloudUploadTable).go();

  /// Ends the account context every Wave belongs to (see [WaveScope]).
  /// Idempotent; also called before a purge runs.
  void invalidateWaveContext() => _waveScope?.invalidate();

  /// Guarantees a pending [WaveScope] settles even if startup storage reads
  /// throw or the keychain is temporarily unreadable. No-op once settled.
  void settleDeviceWaveScope({WaveOwner? fallback = WaveOwner.local}) {
    final scope = _waveScope;
    if (scope == null || _waveSettledByStore) return;
    _waveSettledByStore = true;
    scope.bind(scope.owner ?? fallback);
  }

  Future<void> _waveContextWrites = Future.value();

  /// Sign-out, sign-in or another account: [next] is who may use Waves from
  /// now on (null while the signed-in account is not verified). The outgoing
  /// context ends immediately, in memory; the durable side - every active Wave
  /// ends and the trusted owner is replaced - queues behind it and does not
  /// depend on the purge that follows succeeding.
  void switchWaveOwner(WaveOwner? next) {
    _waveSettledByStore = true;
    _waveScope?.switchTo(next);
    _persistWaveContext(next, endActive: true);
  }

  /// `/v1/me` confirmed [accountId] for the session fingerprinted [mark]. A
  /// no-op for the owner already in force (a restored, trusted session keeps
  /// its Wave); also records the mark of a rotated session.
  Future<void> verifyWaveOwner(String accountId, {required String? mark}) {
    _waveSettledByStore = true;
    final owner = WaveOwner.account(accountId);
    final scope = _waveScope;
    if (scope != null && scope.owner == owner) {
      return _persistWaveContext(owner, mark: mark, endActive: false);
    }
    scope?.switchTo(owner);
    return _persistWaveContext(owner, mark: mark, endActive: true);
  }

  /// A persisted session ([mark]) was restored for [accountId] (null: none
  /// known). Its Waves are trusted only if that account was confirmed for this
  /// very session before the app closed; otherwise nobody's Wave is readable
  /// until it is.
  Future<void> restoreWaveOwner(
    String? accountId, {
    required String? mark,
  }) async {
    final scope = _waveScope;
    if (scope == null) return;
    final row = await (db.select(
      db.waveContextTable,
    )..where((t) => t.id.equals(WaveContextTable.currentId))).getSingleOrNull();
    final owner = accountId == null ? null : WaveOwner.account(accountId);
    final trusted =
        owner != null &&
        mark != null &&
        row?.ownerKey == owner.key &&
        row?.sessionMark == mark;
    _waveSettledByStore = true;
    scope.bind(trusted ? owner : null);
  }

  Future<void> _persistWaveContext(
    WaveOwner? owner, {
    String? mark,
    required bool endActive,
  }) {
    final write = _waveContextWrites.then((_) async {
      try {
        await db.transaction(() async {
          if (endActive) {
            await (db.update(db.waveSessionTable)
                  ..where((t) => t.state.equals(WaveSessionTable.stateActive)))
                .write(
                  const WaveSessionTableCompanion(
                    state: Value(WaveSessionTable.stateEnded),
                  ),
                );
          }
          if (owner == null) {
            await (db.delete(
              db.waveContextTable,
            )..where((t) => t.id.equals(WaveContextTable.currentId))).go();
          } else {
            await db
                .into(db.waveContextTable)
                .insertOnConflictUpdate(
                  WaveContextTableCompanion.insert(
                    id: WaveContextTable.currentId,
                    ownerKey: owner.key,
                    sessionMark: Value(mark),
                  ),
                );
          }
        });
      } catch (error, stackTrace) {
        // The in-memory context already ended; the owner column keeps the
        // rows unreadable for anyone else.
        await AppLogger.warning(
          'Could not store the Wave owner',
          operation: 'owlsonic.wave.owner',
          error: error,
          stackTrace: stackTrace,
        );
      }
    });
    _waveContextWrites = write;
    return write;
  }

  Future<void> _purgeCloudData() => _runInTransaction(() async {
    final rows =
        await (db.selectOnly(db.trackTable)
              ..addColumns([
                db.trackTable.id,
                db.trackTable.pathToFile,
                db.trackTable.imageUrl,
              ])
              ..where(db.trackTable.sourceType.equals(_sourceType)))
            .get();
    final remove = <String>[];
    final keep = <({String id, String path, String? imageUrl})>[];
    for (final row in rows) {
      final id = row.read(db.trackTable.id)!;
      final path = row.read(db.trackTable.pathToFile);
      if (isUserOwnedAudio(path)) {
        keep.add((
          id: id,
          path: path!,
          imageUrl: row.read(db.trackTable.imageUrl),
        ));
      } else {
        remove.add(id);
      }
    }

    // Cloud playlists go first, so only device-only playlists keep entries.
    final playlists = (await db.select(db.cloudPlaylistTable).get())
        .map((p) => p.playlistId)
        .toList();
    for (final chunk in _chunks(playlists)) {
      await (db.delete(db.playlistTable)..where((t) => t.id.isIn(chunk))).go();
    }

    // Server rows of the unified Library belong to the account being left.
    await db.delete(db.externalLibraryItemTable).go();
    await db.delete(db.externalPlayEventTable).go();

    for (final chunk in _chunks(remove)) {
      await _deleteTrackRows(chunk);
    }

    // Account-backed virtual queue entries ('provider' and 'shared') require
    // OwlSonic shared-stream auth; keep 'track' and 'direct' slots intact.
    await (db.delete(
      db.playbackQueueItemTable,
    )..where((t) => t.refKind.isIn(const ['provider', 'shared']))).go();
    await db.customStatement('''
UPDATE playback_session_table
SET current_queue_item_id = NULL
WHERE current_queue_item_id IS NOT NULL
  AND NOT EXISTS (
    SELECT 1 FROM playback_queue_item_table q
    WHERE q.session_id = playback_session_table.id
      AND q.queue_item_id = playback_session_table.current_queue_item_id
  )
''');
    await db.customStatement('''
DELETE FROM playback_session_table
WHERE id NOT IN (SELECT DISTINCT session_id FROM playback_queue_item_table)
''');
    await db.customUpdate(
      'DELETE FROM shared_playable_snapshot_table WHERE ref_key NOT IN '
      "(SELECT ref_kind || ':' || ref_id FROM playback_queue_item_table "
      "WHERE ref_kind <> 'track' AND ref_id IS NOT NULL)",
      updates: {db.sharedPlayableSnapshotTable},
    );

    for (final track in keep) {
      await (db.update(
        db.trackTable,
      )..where((t) => t.id.equals(track.id))).write(
        TrackTableCompanion(
          sourceType: Value(SourceType.localFile.name),
          sourceUri: Value(track.path),
          imageUrl: cloudArtworkTrackId(track.imageUrl) == null
              ? const Value.absent()
              : const Value(null),
        ),
      );
    }
    for (final chunk in _chunks([for (final track in keep) track.id])) {
      await (db.delete(
        db.cloudLibraryItemTable,
      )..where((t) => t.trackId.isIn(chunk))).go();
      await (db.delete(
        db.cloudAnalysisTable,
      )..where((t) => t.trackId.isIn(chunk))).go();
      await (db.delete(db.trackEmbeddingTable)..where(
            (t) =>
                t.trackId.isIn(chunk) &
                t.preprocessingVersion.equals(
                  CloudAnalysisPipeline.preprocessingVersion,
                ),
          ))
          .go();
      await (db.delete(db.trackEmotionAnalysisTable)..where(
            (t) =>
                t.trackId.isIn(chunk) &
                t.modelId.equals(CloudAnalysisPipeline.emotionModelId),
          ))
          .go();
      await (db.delete(
        db.personalMoodAdjustmentTable,
      )..where((t) => t.trackId.isIn(chunk))).go();
    }

    await (db.delete(
      db.listeningSummaryTable,
    )..where((t) => t.sourceType.equals(_sourceType))).go();
    await db.delete(db.cloudUploadTable).go();
    // A Wave is built from this library (seed, cooldown and profile ids), so
    // it does not outlive the account. Its slots stay as manual ones.
    await db.delete(db.waveSessionTable).go();
  });

  /// The user's own audio file (not a managed offline copy of cloud audio).
  static bool isUserOwnedAudio(String? pathToFile) =>
      pathToFile != null &&
      pathToFile.isNotEmpty &&
      !pathToFile.startsWith('$offlineFolder/') &&
      !pathToFile.startsWith('$offlineFolder\\');

  // ── Helpers ──────────────────────────────────────────────────────────────

  Future<CloudLibraryItemTableData?> _cloudRow(String trackId) => (db.select(
    db.cloudLibraryItemTable,
  )..where((t) => t.trackId.equals(trackId))).getSingleOrNull();

  Future<String> _artistName(String trackId) async {
    final rows =
        await (db.select(db.trackArtistTable).join([
                innerJoin(
                  db.artistTable,
                  db.artistTable.id.equalsExp(db.trackArtistTable.artistId),
                ),
              ])
              ..where(db.trackArtistTable.trackId.equals(trackId))
              ..orderBy([OrderingTerm.asc(db.trackArtistTable.position)]))
            .get();
    return rows.map((row) => row.readTable(db.artistTable).name).join(', ');
  }

  Future<void> _replaceArtists(String trackId, String? artistName) async {
    final previous = await (db.select(
      db.trackArtistTable,
    )..where((t) => t.trackId.equals(trackId))).get();
    await (db.delete(
      db.trackArtistTable,
    )..where((t) => t.trackId.equals(trackId))).go();
    final name = artistName?.trim();
    if (name != null && name.isNotEmpty) {
      final artistId = stableArtistId(
        source: SourceType.owlsonic,
        artistName: name,
      );
      await db
          .into(db.artistTable)
          .insertOnConflictUpdate(
            ArtistTableCompanion.insert(id: artistId, name: name),
          );
      await db
          .into(db.trackArtistTable)
          .insert(
            TrackArtistTableCompanion.insert(
              trackId: trackId,
              artistId: artistId,
              position: 0,
            ),
          );
    }
    await _dropOrphanArtists(previous.map((row) => row.artistId));
  }

  /// Row deletion only; cascades remove embeddings, emotions, cloud rows,
  /// playlist references and queue items. Files are never deleted here.
  Future<void> _deleteTrackRows(
    List<String> trackIds, {
    bool notifyDeleted = true,
  }) async {
    if (trackIds.isEmpty) return;
    final artistRows = await (db.select(
      db.trackArtistTable,
    )..where((t) => t.trackId.isIn(trackIds))).get();
    await (db.delete(
      db.downloadTaskTable,
    )..where((t) => t.trackId.isIn(trackIds))).go();
    final deleted = await (db.delete(
      db.trackTable,
    )..where((t) => t.id.isIn(trackIds))).go();
    if (notifyDeleted && deleted > 0) {
      _pendingDeletedIds.addAll(trackIds);
    }
    await _dropOrphanArtists(artistRows.map((row) => row.artistId));
  }

  Future<void> _dropOrphanArtists(Iterable<String> artistIds) async {
    for (final artistId in artistIds.toSet()) {
      final referenced =
          await (db.select(db.trackArtistTable)
                ..where((t) => t.artistId.equals(artistId))
                ..limit(1))
              .getSingleOrNull();
      if (referenced == null) {
        await (db.delete(
          db.artistTable,
        )..where((t) => t.id.equals(artistId))).go();
      }
    }
  }
}

/// Descriptors of the synced canonical analysis, for the model registry.
/// Ranking needs one embedding space, so the space covering the most tracks
/// wins (ties: higher analysis_version). Null when nothing is synced.
extension CloudAnalysisModels on CloudLocalStore {
  Future<MusicAnalysisModels?> cloudModels() async {
    final embedding = await db
        .customSelect(
          '''
SELECT embedding_model, embedding_version, embedding_dimension,
       COUNT(*) AS c, MAX(analysis_version) AS v
FROM cloud_analysis_table
GROUP BY embedding_model, embedding_version, embedding_dimension
ORDER BY c DESC, v DESC
LIMIT 1
''',
          readsFrom: {db.cloudAnalysisTable},
        )
        .getSingleOrNull();
    if (embedding == null) return null;
    final emotion = await db
        .customSelect(
          '''
SELECT emotion_version, COUNT(*) AS c, MAX(analysis_version) AS v
FROM cloud_analysis_table
GROUP BY emotion_version
ORDER BY c DESC, v DESC
LIMIT 1
''',
          readsFrom: {db.cloudAnalysisTable},
        )
        .getSingle();
    return MusicAnalysisModels(
      schemaVersion: 'owlsonic-cloud',
      models: [
        MusicAnalysisModel(
          representation: MusicAnalysisRepresentation.audioGlobal,
          modelId: embedding.read<String>('embedding_model'),
          modelVersion: embedding.read<String>('embedding_version'),
          preprocessingVersion: CloudAnalysisPipeline.preprocessingVersion,
          dimension: embedding.read<int>('embedding_dimension'),
        ),
        MusicAnalysisModel(
          representation: MusicAnalysisRepresentation.audioEmotionGlobal,
          modelId: CloudAnalysisPipeline.emotionModelId,
          modelVersion: emotion.read<String>('emotion_version'),
          preprocessingVersion: CloudAnalysisPipeline.preprocessingVersion,
        ),
      ],
    );
  }
}

class _SnapshotSeen {
  final tracks = <String>{};
  final playlists = <String>{};
  final externalItems = <String>{};

  /// Set when the snapshot contained events this client could not read, so
  /// the absence of a row proves nothing.
  bool sweepUnsafe = false;
}

String _describeSkipped(List<SyncEventSkipped> skipped) {
  final counts = <String, int>{};
  for (final s in skipped) {
    final key = '${s.raw.type}@${s.raw.version}';
    counts[key] = (counts[key] ?? 0) + 1;
  }
  return counts.entries.map((e) => '${e.key}x${e.value}').join(',');
}

extension CloudAnalysisStatuses on CloudLocalStore {
  /// Backend analysis status per cloud track (`pending` / `ready` / `failed`).
  Stream<Map<String, String>> watchAnalysisStatuses() =>
      (db.selectOnly(db.cloudLibraryItemTable)..addColumns([
            db.cloudLibraryItemTable.trackId,
            db.cloudLibraryItemTable.analysisStatus,
          ]))
          .watch()
          .map(
            (rows) => {
              for (final row in rows)
                row.read(db.cloudLibraryItemTable.trackId)!:
                    row.read(db.cloudLibraryItemTable.analysisStatus)!,
            },
          );
}
