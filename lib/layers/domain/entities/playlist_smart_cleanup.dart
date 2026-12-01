import 'package:equatable/equatable.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';

enum CleanupReason {
  duplicate,
  skipped,
  forgotten,
  vibeMismatch,
  broken;

  static CleanupReason fromName(String raw) {
    return CleanupReason.values.firstWhere(
      (r) => r.name == raw,
      orElse: () => CleanupReason.forgotten,
    );
  }
}

/// A track removed from a playlist via Smart Cleanup and stored in the
/// dedicated system Archive (not a regular playlist).
class ArchivedPlaylistTrack extends Equatable {
  const ArchivedPlaylistTrack({
    required this.id,
    required this.playlistId,
    required this.playlistName,
    required this.trackId,
    required this.reason,
    this.reasonDetail,
    required this.archivedAt,
    this.track,
  });

  final String id;
  final String playlistId;
  final String playlistName;
  final String trackId;
  final CleanupReason reason;
  final String? reasonDetail;
  final DateTime archivedAt;
  final Track? track;

  @override
  List<Object?> get props => [
    id,
    playlistId,
    playlistName,
    trackId,
    reason,
    reasonDetail,
    archivedAt,
    track,
  ];
}

class DuplicateCleanupGroup extends Equatable {
  const DuplicateCleanupGroup({
    required this.groupKey,
    required this.tracks,
    required this.recommendedKeepTrackId,
    required this.playCounts,
  });

  final String groupKey;
  final List<Track> tracks;
  final String recommendedKeepTrackId;
  final Map<String, int> playCounts;

  @override
  List<Object?> get props => [
    groupKey,
    tracks,
    recommendedKeepTrackId,
    playCounts,
  ];
}

class SkippedCleanupItem extends Equatable {
  const SkippedCleanupItem({
    required this.track,
    required this.consecutiveSkips,
    required this.averageSkipPositionMs,
  });

  final Track track;
  final int consecutiveSkips;
  final int averageSkipPositionMs;

  @override
  List<Object?> get props => [track, consecutiveSkips, averageSkipPositionMs];
}

class ForgottenCleanupItem extends Equatable {
  const ForgottenCleanupItem({
    required this.track,
    required this.daysSinceLastPlay,
    required this.neverPlayed,
  });

  final Track track;
  final int daysSinceLastPlay;
  final bool neverPlayed;

  @override
  List<Object?> get props => [track, daysSinceLastPlay, neverPlayed];
}

class VibeMismatchCleanupItem extends Equatable {
  const VibeMismatchCleanupItem({
    required this.track,
    required this.distanceFromCentroid,
    required this.playlistValence,
    required this.playlistArousal,
    required this.trackValence,
    required this.trackArousal,
  });

  final Track track;
  final double distanceFromCentroid;
  final double playlistValence;
  final double playlistArousal;
  final double trackValence;
  final double trackArousal;

  @override
  List<Object?> get props => [
    track,
    distanceFromCentroid,
    playlistValence,
    playlistArousal,
    trackValence,
    trackArousal,
  ];
}

class BrokenCleanupItem extends Equatable {
  const BrokenCleanupItem({
    required this.track,
    required this.missingFile,
    required this.downloadFailed,
  });

  final Track track;
  final bool missingFile;
  final bool downloadFailed;

  @override
  List<Object?> get props => [track, missingFile, downloadFailed];
}

class PlaylistCleanupReport extends Equatable {
  const PlaylistCleanupReport({
    required this.playlistId,
    required this.playlistName,
    this.duplicates = const [],
    this.skipped = const [],
    this.forgotten = const [],
    this.vibeMismatches = const [],
    this.broken = const [],
  });

  final String playlistId;
  final String playlistName;
  final List<DuplicateCleanupGroup> duplicates;
  final List<SkippedCleanupItem> skipped;
  final List<ForgottenCleanupItem> forgotten;
  final List<VibeMismatchCleanupItem> vibeMismatches;
  final List<BrokenCleanupItem> broken;

  int get totalCount =>
      duplicates.length +
      skipped.length +
      forgotten.length +
      vibeMismatches.length +
      broken.length;

  bool get isEmpty => totalCount == 0;

  @override
  List<Object?> get props => [
    playlistId,
    playlistName,
    duplicates,
    skipped,
    forgotten,
    vibeMismatches,
    broken,
  ];
}
