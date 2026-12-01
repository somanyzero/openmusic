import 'dart:async';
import 'dart:math' as math;

import 'package:owlsonic/layers/domain/entities/download_track_task.dart';
import 'package:owlsonic/layers/domain/entities/listening_event.dart';
import 'package:owlsonic/layers/domain/entities/mood_map.dart';
import 'package:owlsonic/layers/domain/entities/playlist.dart';
import 'package:owlsonic/layers/domain/entities/playlist_smart_cleanup.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/repositories/download_task_repository.dart';
import 'package:owlsonic/layers/domain/repositories/listening_event_repository.dart';
import 'package:owlsonic/layers/domain/repositories/mood_map_repository.dart';
import 'package:owlsonic/layers/domain/repositories/playlist_archive_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';

/// Analyzes a playlist across all 5 Smart Cleanup criteria:
/// 1. Duplicates (contentIdentity or normalized title+artists + close duration)
/// 2. Chronic skips (>= [minConsecutiveSkips] consecutive skipNext events)
/// 3. Forgotten (in library > [forgottenDays] without recent play; skips 💎)
/// 4. Vibe mismatch (mood distance outlier from playlist centroid; skips 💎)
/// 5. Broken / unavailable (missing local file or failed download task)
class PlaylistSmartCleanupService {
  PlaylistSmartCleanupService({
    required TrackRepository tracks,
    required ListeningEventRepository listeningEvents,
    required MoodMapRepository moods,
    required PlaylistArchiveRepository archive,
    DownloadTaskRepository? downloadTasks,
    FutureOr<bool> Function(String path)? fileExists,
    DateTime Function()? now,
    this.minConsecutiveSkips = 3,
    this.forgottenDays = 90,
    this.minMoodTracksForVibeCheck = 4,
    this.vibeDistanceThreshold = 0.85,
  }) : _tracks = tracks,
       _listeningEvents = listeningEvents,
       _moods = moods,
       _archive = archive,
       _downloadTasks = downloadTasks,
       _fileExists = fileExists,
       _now = now ?? DateTime.now;

  final TrackRepository _tracks;
  final ListeningEventRepository _listeningEvents;
  final MoodMapRepository _moods;
  final PlaylistArchiveRepository _archive;
  final DownloadTaskRepository? _downloadTasks;
  final FutureOr<bool> Function(String path)? _fileExists;
  final DateTime Function() _now;

  final int minConsecutiveSkips;
  final int forgottenDays;
  final int minMoodTracksForVibeCheck;
  final double vibeDistanceThreshold;

  Future<PlaylistCleanupReport> analyze(
    Playlist playlist, {
    List<Track>? tracksOverride,
  }) async {
    final tracks =
        tracksOverride ?? await _tracks.getTracksByIds(playlist.trackIds);
    if (tracks.isEmpty) {
      return PlaylistCleanupReport(
        playlistId: playlist.id,
        playlistName: playlist.name,
      );
    }

    final dismissed = await _archive.getDismissedKeys(playlist.id);
    final eventsLoad = await _safeLoadEvents();
    final events = eventsLoad.events;
    final moodTracks = await _safeLoadMoods();
    final failedDownloadTrackIds = await _safeLoadFailedDownloadIds();

    final eventsByTrack = <String, List<ListeningEvent>>{};
    for (final event in events) {
      (eventsByTrack[event.trackId] ??= []).add(event);
    }
    for (final list in eventsByTrack.values) {
      list.sort((a, b) => a.occurredAt.compareTo(b.occurredAt));
    }

    final playCounts = <String, int>{
      for (final track in tracks)
        track.id: (eventsByTrack[track.id] ?? const [])
            .where(
              (e) =>
                  e.type == ListeningEventType.playStarted ||
                  e.type == ListeningEventType.trackCompleted,
            )
            .length,
    };

    final duplicates = _findDuplicates(tracks, playCounts, dismissed);
    final duplicateIds = {
      for (final g in duplicates)
        for (final t in g.tracks) t.id,
    };

    final broken = await _findBroken(tracks, failedDownloadTrackIds, dismissed);
    final brokenIds = {for (final b in broken) b.track.id};

    final skipped = eventsLoad.loaded
        ? _findSkipped(tracks, eventsByTrack, dismissed, brokenIds)
        : const <SkippedCleanupItem>[];
    final skippedIds = {for (final s in skipped) s.track.id};

    final forgotten = eventsLoad.loaded
        ? _findForgotten(tracks, eventsByTrack, dismissed, {
            ...brokenIds,
            ...skippedIds,
            ...duplicateIds,
          })
        : const <ForgottenCleanupItem>[];

    final vibeMismatches = _findVibeMismatches(
      tracks,
      moodTracks,
      dismissed,
      brokenIds,
    );

    return PlaylistCleanupReport(
      playlistId: playlist.id,
      playlistName: playlist.name,
      duplicates: duplicates,
      skipped: skipped,
      forgotten: forgotten,
      vibeMismatches: vibeMismatches,
      broken: broken,
    );
  }

  List<DuplicateCleanupGroup> _findDuplicates(
    List<Track> tracks,
    Map<String, int> playCounts,
    Set<String> dismissed,
  ) {
    final buckets = <String, List<Track>>{};
    for (final track in tracks) {
      final key = _duplicateSignature(track);
      (buckets[key] ??= []).add(track);
    }

    final groups = <DuplicateCleanupGroup>[];
    for (final entry in buckets.entries) {
      if (entry.value.length < 2) continue;
      // Verify duration proximity (within 5 seconds) when matched by title/artist
      final groupTracks = entry.value;
      final baseMs = groupTracks.first.duration.inMilliseconds;
      final closeEnough = groupTracks.every(
        (t) =>
            (t.contentIdentity != null &&
                t.contentIdentity == groupTracks.first.contentIdentity) ||
            baseMs == 0 ||
            t.duration.inMilliseconds == 0 ||
            (t.duration.inMilliseconds - baseMs).abs() <= 5000,
      );
      if (!closeEnough) continue;

      final sortedIds = groupTracks.map((t) => t.id).toList()..sort();
      final groupKey = sortedIds.join('|');
      if (dismissed.contains('${CleanupReason.duplicate.name}:$groupKey')) {
        continue;
      }

      // Recommend keeping: local file > higher likeLevel > higher play count > earlier added
      final ranked = List<Track>.of(groupTracks)
        ..sort((a, b) {
          final localA = a.filePath != null ? 1 : 0;
          final localB = b.filePath != null ? 1 : 0;
          if (localA != localB) return localB.compareTo(localA);
          if (a.likeLevel.value != b.likeLevel.value) {
            return b.likeLevel.value.compareTo(a.likeLevel.value);
          }
          final playsA = playCounts[a.id] ?? 0;
          final playsB = playCounts[b.id] ?? 0;
          if (playsA != playsB) return playsB.compareTo(playsA);
          return a.addedAt.compareTo(b.addedAt);
        });

      groups.add(
        DuplicateCleanupGroup(
          groupKey: groupKey,
          tracks: groupTracks,
          recommendedKeepTrackId: ranked.first.id,
          playCounts: {
            for (final t in groupTracks) t.id: playCounts[t.id] ?? 0,
          },
        ),
      );
    }
    return groups;
  }

  List<SkippedCleanupItem> _findSkipped(
    List<Track> tracks,
    Map<String, List<ListeningEvent>> eventsByTrack,
    Set<String> dismissed,
    Set<String> excludedIds,
  ) {
    final result = <SkippedCleanupItem>[];
    for (final track in tracks) {
      if (excludedIds.contains(track.id)) continue;
      if (dismissed.contains('${CleanupReason.skipped.name}:${track.id}')) {
        continue;
      }
      final trackEvents = eventsByTrack[track.id];
      if (trackEvents == null || trackEvents.isEmpty) continue;

      var consecutiveSkips = 0;
      var skipPositionSum = 0;
      for (var i = trackEvents.length - 1; i >= 0; i--) {
        final event = trackEvents[i];
        if (event.type == ListeningEventType.skipNext) {
          consecutiveSkips++;
          skipPositionSum += event.positionMs ?? event.listenedMs ?? 0;
        } else if (event.type == ListeningEventType.trackCompleted ||
            event.type == ListeningEventType.replay) {
          break;
        }
      }
      if (consecutiveSkips >= minConsecutiveSkips) {
        result.add(
          SkippedCleanupItem(
            track: track,
            consecutiveSkips: consecutiveSkips,
            averageSkipPositionMs: skipPositionSum ~/ consecutiveSkips,
          ),
        );
      }
    }
    result.sort((a, b) => b.consecutiveSkips.compareTo(a.consecutiveSkips));
    return result;
  }

  List<ForgottenCleanupItem> _findForgotten(
    List<Track> tracks,
    Map<String, List<ListeningEvent>> eventsByTrack,
    Set<String> dismissed,
    Set<String> excludedIds,
  ) {
    final now = _now();
    final result = <ForgottenCleanupItem>[];
    for (final track in tracks) {
      if (excludedIds.contains(track.id)) continue;
      if (track.likeLevel.protectsFromSmartCleanup) continue;
      if (dismissed.contains('${CleanupReason.forgotten.name}:${track.id}')) {
        continue;
      }
      final trackEvents = eventsByTrack[track.id] ?? const <ListeningEvent>[];
      final plays = trackEvents.where(
        (e) =>
            e.type == ListeningEventType.playStarted ||
            e.type == ListeningEventType.trackCompleted,
      );
      if (plays.isEmpty) {
        final daysAdded = now.difference(track.addedAt).inDays;
        if (daysAdded >= forgottenDays) {
          result.add(
            ForgottenCleanupItem(
              track: track,
              daysSinceLastPlay: daysAdded,
              neverPlayed: true,
            ),
          );
        }
      } else {
        final lastPlay = plays.last.occurredAt;
        final daysSince = now.difference(lastPlay).inDays;
        if (daysSince >= forgottenDays) {
          result.add(
            ForgottenCleanupItem(
              track: track,
              daysSinceLastPlay: daysSince,
              neverPlayed: false,
            ),
          );
        }
      }
    }
    result.sort((a, b) => b.daysSinceLastPlay.compareTo(a.daysSinceLastPlay));
    return result;
  }

  List<VibeMismatchCleanupItem> _findVibeMismatches(
    List<Track> tracks,
    List<MoodMapTrack> moodTracks,
    Set<String> dismissed,
    Set<String> excludedIds,
  ) {
    final moodById = {for (final m in moodTracks) m.track.id: m};
    final analyzed = [for (final t in tracks) ?moodById[t.id]];
    if (analyzed.length < minMoodTracksForVibeCheck) return const [];

    final meanV =
        analyzed.fold<double>(0, (s, m) => s + m.valence) / analyzed.length;
    final meanA =
        analyzed.fold<double>(0, (s, m) => s + m.arousal) / analyzed.length;

    final result = <VibeMismatchCleanupItem>[];
    for (final m in analyzed) {
      final track = m.track;
      if (excludedIds.contains(track.id)) continue;
      if (track.likeLevel.protectsFromSmartCleanup) continue;
      if (dismissed.contains(
        '${CleanupReason.vibeMismatch.name}:${track.id}',
      )) {
        continue;
      }
      final dv = m.valence - meanV;
      final da = m.arousal - meanA;
      final distance = math.sqrt(dv * dv + da * da);
      if (distance >= vibeDistanceThreshold) {
        result.add(
          VibeMismatchCleanupItem(
            track: track,
            distanceFromCentroid: distance,
            playlistValence: meanV,
            playlistArousal: meanA,
            trackValence: m.valence,
            trackArousal: m.arousal,
          ),
        );
      }
    }
    result.sort(
      (a, b) => b.distanceFromCentroid.compareTo(a.distanceFromCentroid),
    );
    return result;
  }

  Future<List<BrokenCleanupItem>> _findBroken(
    List<Track> tracks,
    Set<String> failedDownloadTrackIds,
    Set<String> dismissed,
  ) async {
    final result = <BrokenCleanupItem>[];
    final fileExists = _fileExists;
    for (final track in tracks) {
      if (dismissed.contains('${CleanupReason.broken.name}:${track.id}')) {
        continue;
      }
      final downloadFailed = failedDownloadTrackIds.contains(track.id);
      final missingFile =
          !track.isCloudTrack &&
          fileExists != null &&
          track.filePath != null &&
          track.filePath!.isNotEmpty &&
          !await fileExists(track.filePath!);
      if (downloadFailed || missingFile) {
        result.add(
          BrokenCleanupItem(
            track: track,
            missingFile: missingFile,
            downloadFailed: downloadFailed,
          ),
        );
      }
    }
    return result;
  }

  static String _duplicateSignature(Track track) {
    if (track.contentIdentity != null && track.contentIdentity!.isNotEmpty) {
      return 'cid:${track.contentIdentity}';
    }
    final title = _normalize(track.title);
    final artists = track.artists.map((a) => _normalize(a.name)).join(',');
    return 'meta:$title|$artists';
  }

  static String _normalize(String raw) =>
      raw.toLowerCase().replaceAll(RegExp(r'[^a-z0-9а-яё]+'), ' ').trim();

  Future<({List<ListeningEvent> events, bool loaded})> _safeLoadEvents() async {
    try {
      return (events: await _listeningEvents.getAll(), loaded: true);
    } on Object {
      return (events: const <ListeningEvent>[], loaded: false);
    }
  }

  Future<List<MoodMapTrack>> _safeLoadMoods() async {
    try {
      return await _moods.loadTracks();
    } on Object {
      return const [];
    }
  }

  Future<Set<String>> _safeLoadFailedDownloadIds() async {
    final repo = _downloadTasks;
    if (repo == null) return const {};
    try {
      final tasks = await repo.watchAll().first;
      return {
        for (final t in tasks)
          if (t.status == DownloadStatus.failed) t.trackId,
      };
    } on Object {
      return const {};
    }
  }
}
