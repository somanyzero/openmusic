part of 'mood_map_cubit.dart';

enum MoodMapStatus { initial, loading, ready, failure }

class MoodMapState extends Equatable {
  const MoodMapState({
    this.status = MoodMapStatus.initial,
    this.tracks = const [],
    this.targetValence,
    this.targetArousal,
    this.mode = MoodWaveMode.stay,
    this.radius = 0.16,
    this.selectedTrackId,
    this.error,
  });

  final MoodMapStatus status;
  final List<MoodMapTrack> tracks;
  final double? targetValence;
  final double? targetArousal;
  final MoodWaveMode mode;
  final double radius;
  final String? selectedTrackId;
  final UiError? error;

  MoodMapTrack? get selectedTrack {
    for (final track in tracks) {
      if (track.track.id == selectedTrackId) return track;
    }
    return null;
  }

  List<MoodMapTrack> get nearbyTracks {
    final targetV = targetValence;
    final targetA = targetArousal;
    if (targetV == null || targetA == null) return const [];
    final inside = tracks
        .where(
          (track) =>
              track.track.isReadyToPlay &&
              track.track.source.isAvailable &&
              MoodMapGeometry.withinRadius(
                valence: track.valence,
                arousal: track.arousal,
                targetValence: targetV,
                targetArousal: targetA,
                radius: radius,
              ),
        )
        .toList();
    inside.sort((a, b) {
      final da =
          (a.valence - targetV) * (a.valence - targetV) +
          (a.arousal - targetA) * (a.arousal - targetA);
      final db =
          (b.valence - targetV) * (b.valence - targetV) +
          (b.arousal - targetA) * (b.arousal - targetA);
      return da.compareTo(db);
    });
    return inside;
  }

  Set<String> get tracksInsideRadius =>
      nearbyTracks.map((track) => track.track.id).toSet();

  MoodMapState copyWith({
    MoodMapStatus? status,
    List<MoodMapTrack>? tracks,
    Object? targetValence = _unsetMoodMapValue,
    Object? targetArousal = _unsetMoodMapValue,
    MoodWaveMode? mode,
    double? radius,
    Object? selectedTrackId = _unsetMoodMapValue,
    Object? error = _unsetMoodMapValue,
  }) => MoodMapState(
    status: status ?? this.status,
    tracks: tracks ?? this.tracks,
    targetValence: identical(targetValence, _unsetMoodMapValue)
        ? this.targetValence
        : targetValence as double?,
    targetArousal: identical(targetArousal, _unsetMoodMapValue)
        ? this.targetArousal
        : targetArousal as double?,
    mode: mode ?? this.mode,
    radius: radius ?? this.radius,
    selectedTrackId: identical(selectedTrackId, _unsetMoodMapValue)
        ? this.selectedTrackId
        : selectedTrackId as String?,
    error: identical(error, _unsetMoodMapValue)
        ? this.error
        : error as UiError?,
  );

  @override
  List<Object?> get props => [
    status,
    tracks,
    targetValence,
    targetArousal,
    mode,
    radius,
    selectedTrackId,
    error,
  ];
}

const _unsetMoodMapValue = Object();
