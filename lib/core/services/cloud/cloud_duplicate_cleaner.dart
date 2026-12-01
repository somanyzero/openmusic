import 'package:drift/drift.dart';
import 'package:owlsonic/core/network/owlsonic/auth_session.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/repositories/cloud_local_store.dart';
import 'package:owlsonic/layers/data/repositories/cloud_upload_store.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/repositories/cloud_repositories.dart';

/// Automatically detects and merges duplicate tracks produced by overlapping
/// migration passes or local-vs-cloud sign-in syncs:
///
/// 1. Local non-cloud tracks (`youtube`, `soundcloud`, `spotify`, `device`)
///    that already have an equivalent `owlsonic` cloud row are merged into the
///    cloud row so local `.m4a` files, covers, playlists, likes, lyrics and
///    play history are preserved without re-uploading.
/// 2. Duplicate `owlsonic` cloud rows (sharing the same `source_track_id` /
///    `audio_path` in `cloud_upload_table`, the same `content_identity`, or
///    identical `(canonical_title, canonical_artist_name, duration_ms)`) are
///    consolidated into the primary row (preferring local file presence,
///    playlist memberships, likes, and earliest `added_at`), and redundant
///    duplicates are removed both locally and on the server (`DELETE /v1/library/{id}`).
class CloudDuplicateCleaner {
  CloudDuplicateCleaner({
    required AppDatabase db,
    required CloudLocalStore store,
    required AuthSession session,
    CloudLibraryRepository? remoteLibrary,
  }) : _db = db,
       _store = store,
       _session = session,
       _remoteLibrary = remoteLibrary;

  final AppDatabase _db;
  final CloudLocalStore _store;
  final AuthSession _session;
  final CloudLibraryRepository? _remoteLibrary;

  Future<int>? _running;

  Future<int> run() {
    final active = _running;
    if (active != null) return active;
    final pass = _execute().whenComplete(() => _running = null);
    _running = pass;
    return pass;
  }

  Future<int> _execute() async {
    var mergedCount = 0;
    try {
      final epoch = _session.epoch;
      mergedCount += await _mergeCloudDuplicates(epoch);
      mergedCount += await _mergeLocalIntoCloud();
    } catch (error, stackTrace) {
      await AppLogger.warning(
        'Cloud duplicate cleanup pass failed.',
        operation: 'owlsonic.dedup',
        error: error,
        stackTrace: stackTrace,
      );
    }
    return mergedCount;
  }

  Future<int> _mergeCloudDuplicates(int epoch) async {
    final cloudTracks = await (_db.select(
      _db.trackTable,
    )..where((t) => t.sourceType.equals(SourceType.owlsonic.name))).get();
    if (cloudTracks.length < 2) return 0;

    final trackById = {for (final t in cloudTracks) t.id: t};
    final cloudMetaById = {
      for (final c in await _db.select(_db.cloudLibraryItemTable).get())
        c.trackId: c,
    };
    final uploads = await (_db.select(
      _db.cloudUploadTable,
    )..where((t) => t.status.equals(CloudUploadStatus.succeeded.name))).get();
    final playlistCounts = <String, int>{};
    for (final row in await _db.select(_db.playlistTrackTable).get()) {
      playlistCounts[row.trackId] = (playlistCounts[row.trackId] ?? 0) + 1;
    }

    // Union-Find over cloud track IDs that represent the exact same song.
    final parent = <String, String>{for (final t in cloudTracks) t.id: t.id};
    String find(String x) {
      var root = x;
      while (parent[root] != root) {
        root = parent[root]!;
      }
      var cur = x;
      while (cur != root) {
        final next = parent[cur]!;
        parent[cur] = root;
        cur = next;
      }
      return root;
    }

    void union(String a, String b) {
      final ra = find(a);
      final rb = find(b);
      if (ra != rb) parent[rb] = ra;
    }

    // 1. Group by `source_track_id` and `audio_path` in `cloud_upload_table`.
    final firstBySourceId = <String, String>{};
    final firstByAudioPath = <String, String>{};
    for (final u in uploads) {
      if (!trackById.containsKey(u.trackId)) continue;
      final sourceId = u.sourceTrackId?.trim();
      if (sourceId != null && sourceId.isNotEmpty) {
        final prev = firstBySourceId.putIfAbsent(sourceId, () => u.trackId);
        union(prev, u.trackId);
      }
      final audioPath = u.audioPath.trim();
      if (audioPath.isNotEmpty) {
        final prev = firstByAudioPath.putIfAbsent(audioPath, () => u.trackId);
        union(prev, u.trackId);
      }
    }

    // 2. Group by non-empty `contentIdentity`.
    final firstByIdentity = <String, String>{};
    for (final t in cloudTracks) {
      final cid = t.contentIdentity?.trim();
      if (cid != null && cid.isNotEmpty) {
        final prev = firstByIdentity.putIfAbsent(cid, () => t.id);
        union(prev, t.id);
      }
    }

    // 3. Group by exact normalized `(canonical_title, canonical_artist, duration bucket)`.
    final bySignature = <String, List<TrackTableData>>{};
    for (final t in cloudTracks) {
      final meta = cloudMetaById[t.id];
      final title = _norm(meta?.canonicalTitle ?? t.title);
      if (title.isEmpty) continue;
      final artist = _norm(meta?.canonicalArtistName ?? '');
      final durationMs = meta?.durationMs ?? t.durationMs ?? 0;
      if (durationMs <= 0) continue;
      final key = '$title|$artist';
      final bucket = bySignature.putIfAbsent(key, () => []);
      for (final other in bucket) {
        final otherDur =
            cloudMetaById[other.id]?.durationMs ?? other.durationMs ?? 0;
        if ((durationMs - otherDur).abs() <= 1500) {
          union(other.id, t.id);
          break;
        }
      }
      bucket.add(t);
    }

    final groups = <String, List<TrackTableData>>{};
    for (final t in cloudTracks) {
      groups.putIfAbsent(find(t.id), () => []).add(t);
    }

    var merged = 0;
    for (final group in groups.values) {
      if (group.length < 2) continue;
      group.sort(
        (a, b) => _compareCloudPriority(
          a,
          b,
          cloudMetaById: cloudMetaById,
          playlistCounts: playlistCounts,
        ),
      );
      final winner = group.first;
      for (final loser in group.skip(1)) {
        final remote = _remoteLibrary;
        if (remote != null &&
            _session.isSignedIn &&
            _session.isCurrent(epoch)) {
          try {
            await remote.delete(loser.id);
          } on OwlSonicApiException catch (e) {
            // 404 means already deleted remotely; otherwise postpone remote
            // delete if offline so snapshot sync doesn't resurrect it silently.
            if (e.statusCode != 404) {
              await AppLogger.warning(
                'Deferred remote deletion of duplicate track ${loser.id}.',
                operation: 'owlsonic.dedup.remote_delete',
                error: e,
              );
              continue;
            }
          }
        }

        final ok = await _store.mergeTrackIntoWinner(
          duplicateTrackId: loser.id,
          winnerTrackId: winner.id,
        );
        if (ok) {
          merged++;
          await (_db.update(_db.cloudUploadTable)
                ..where((t) => t.trackId.equals(loser.id)))
              .write(CloudUploadTableCompanion(trackId: Value(winner.id)));
          await _collapseDuplicateQueueSlots(winner.id);
        }
      }
    }
    return merged;
  }

  Future<int> _mergeLocalIntoCloud() async {
    final allTracks = await _db.select(_db.trackTable).get();
    final cloudTracks = allTracks
        .where((t) => t.sourceType == SourceType.owlsonic.name)
        .toList();
    final localTracks = allTracks
        .where((t) => t.sourceType != SourceType.owlsonic.name)
        .toList();
    if (cloudTracks.isEmpty || localTracks.isEmpty) return 0;

    final cloudMetaById = {
      for (final c in await _db.select(_db.cloudLibraryItemTable).get())
        c.trackId: c,
    };
    final artistNamesByTrack = await _loadArtistNames();
    final cloudTrackIdSet = {for (final c in cloudTracks) c.id};
    final cloudBySourceTrackId = <String, String>{};
    for (final u
        in await (_db.select(_db.cloudUploadTable)..where(
              (t) =>
                  t.sourceTrackId.isNotNull() &
                  t.status.equals(CloudUploadStatus.succeeded.name),
            ))
            .get()) {
      if (cloudTrackIdSet.contains(u.trackId)) {
        cloudBySourceTrackId[u.sourceTrackId!] = u.trackId;
      }
    }

    // Pre-index cloud tracks once (`O(C)`) so matching `L` local tracks runs in
    // `O(L + C)` instead of `O(L * C)` millions of RegExp evaluations on UI isolate.
    final cloudByContentIdentity = <String, String>{};
    final cloudByTitle = <String, List<_IndexedCloudCandidate>>{};
    for (final cloud in cloudTracks) {
      final cid = cloud.contentIdentity?.trim();
      if (cid != null && cid.isNotEmpty) {
        cloudByContentIdentity.putIfAbsent(cid, () => cloud.id);
      }
      final meta = cloudMetaById[cloud.id];
      final cTitle = _norm(cloud.title);
      final canonTitle = _norm(meta?.canonicalTitle ?? '');
      if (cTitle.isEmpty && canonTitle.isEmpty) continue;
      final entry = _IndexedCloudCandidate(
        id: cloud.id,
        durationMs: meta?.durationMs ?? cloud.durationMs ?? 0,
        artist: _norm(artistNamesByTrack[cloud.id] ?? ''),
        canonArtist: _norm(meta?.canonicalArtistName ?? ''),
      );
      if (cTitle.isNotEmpty) {
        cloudByTitle.putIfAbsent(cTitle, () => []).add(entry);
      }
      if (canonTitle.isNotEmpty && canonTitle != cTitle) {
        cloudByTitle.putIfAbsent(canonTitle, () => []).add(entry);
      }
    }

    var merged = 0;
    for (final local in localTracks) {
      String? targetCloudId = cloudBySourceTrackId[local.id];
      if (targetCloudId == null &&
          local.contentIdentity != null &&
          local.contentIdentity!.trim().isNotEmpty) {
        targetCloudId = cloudByContentIdentity[local.contentIdentity!.trim()];
      }
      if (targetCloudId == null) {
        final localTitle = _norm(local.title);
        final candidates = localTitle.isEmpty ? null : cloudByTitle[localTitle];
        if (candidates != null) {
          final localArtist = _norm(artistNamesByTrack[local.id] ?? '');
          final localDur = local.durationMs ?? 0;
          for (final cloud in candidates) {
            if (localDur > 0 &&
                cloud.durationMs > 0 &&
                (localDur - cloud.durationMs).abs() > 2500) {
              continue;
            }
            if (localArtist.isEmpty ||
                localArtist == cloud.artist ||
                localArtist == cloud.canonArtist) {
              targetCloudId = cloud.id;
              break;
            }
          }
        }
      }

      if (targetCloudId != null) {
        final ok = await _store.mergeTrackIntoWinner(
          duplicateTrackId: local.id,
          winnerTrackId: targetCloudId,
        );
        if (ok) {
          merged++;
          await _collapseDuplicateQueueSlots(targetCloudId);
        }
      }
    }
    return merged;
  }

  /// Removes back-to-back or redundant queue slots created when the user played
  /// a library view that contained both copies of the duplicated track.
  Future<void> _collapseDuplicateQueueSlots(String winnerId) async {
    final sessions = await _db.select(_db.playbackSessionTable).get();
    for (final session in sessions) {
      final items =
          await (_db.select(_db.playbackQueueItemTable)
                ..where((t) => t.sessionId.equals(session.id))
                ..orderBy([(t) => OrderingTerm.asc(t.position)]))
              .get();
      var seenWinner = false;
      final kept = <PlaybackQueueItemTableData>[];
      for (final item in items) {
        if (item.trackId == winnerId) {
          if (seenWinner) continue;
          seenWinner = true;
        }
        kept.add(item);
      }
      if (kept.length == items.length) continue;
      await _db.transaction(() async {
        await (_db.delete(
          _db.playbackQueueItemTable,
        )..where((t) => t.sessionId.equals(session.id))).go();
        for (var i = 0; i < kept.length; i++) {
          await _db
              .into(_db.playbackQueueItemTable)
              .insert(kept[i].copyWith(position: i));
        }
      });
    }
  }

  Future<Map<String, String>> _loadArtistNames() async {
    final rows = await (_db.select(_db.trackArtistTable).join([
      innerJoin(
        _db.artistTable,
        _db.artistTable.id.equalsExp(_db.trackArtistTable.artistId),
      ),
    ])..orderBy([OrderingTerm.asc(_db.trackArtistTable.position)])).get();
    final map = <String, List<String>>{};
    for (final row in rows) {
      final ta = row.readTable(_db.trackArtistTable);
      final artist = row.readTable(_db.artistTable);
      map.putIfAbsent(ta.trackId, () => []).add(artist.name);
    }
    return {for (final entry in map.entries) entry.key: entry.value.join(', ')};
  }

  static int _compareCloudPriority(
    TrackTableData a,
    TrackTableData b, {
    required Map<String, CloudLibraryItemTableData> cloudMetaById,
    required Map<String, int> playlistCounts,
  }) {
    final aHasFile = (a.pathToFile?.isNotEmpty ?? false) ? 1 : 0;
    final bHasFile = (b.pathToFile?.isNotEmpty ?? false) ? 1 : 0;
    if (aHasFile != bHasFile) return bHasFile.compareTo(aHasFile);

    final aPlaylists = playlistCounts[a.id] ?? 0;
    final bPlaylists = playlistCounts[b.id] ?? 0;
    if (aPlaylists != bPlaylists) return bPlaylists.compareTo(aPlaylists);

    final aHasCid = (a.contentIdentity?.isNotEmpty ?? false) ? 1 : 0;
    final bHasCid = (b.contentIdentity?.isNotEmpty ?? false) ? 1 : 0;
    if (aHasCid != bHasCid) return bHasCid.compareTo(aHasCid);

    final aLiked = ((cloudMetaById[a.id]?.favorite ?? false) || a.likeLevel > 0)
        ? 1
        : 0;
    final bLiked = ((cloudMetaById[b.id]?.favorite ?? false) || b.likeLevel > 0)
        ? 1
        : 0;
    if (aLiked != bLiked) return bLiked.compareTo(aLiked);

    final aAdded = a.addedAt?.millisecondsSinceEpoch ?? (1 << 60);
    final bAdded = b.addedAt?.millisecondsSinceEpoch ?? (1 << 60);
    if (aAdded != bAdded) return aAdded.compareTo(bAdded);

    return a.id.compareTo(b.id);
  }

  static final _ws = RegExp(r'\s+');

  static String _norm(String value) =>
      value.toLowerCase().replaceAll(_ws, ' ').trim();
}

final class _IndexedCloudCandidate {
  const _IndexedCloudCandidate({
    required this.id,
    required this.durationMs,
    required this.artist,
    required this.canonArtist,
  });

  final String id;
  final int durationMs;
  final String artist;
  final String canonArtist;
}
