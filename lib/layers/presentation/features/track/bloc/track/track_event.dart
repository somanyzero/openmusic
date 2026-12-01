part of 'track_bloc.dart';

sealed class TrackEvent extends Equatable {
  const TrackEvent();

  @override
  List<Object> get props => [];
}

class LoadTracksEvent extends TrackEvent {}

class RemoveTrackEvent extends TrackEvent {
  final String trackId;
  final Completer<void>? completer;

  const RemoveTrackEvent(this.trackId, {this.completer});

  @override
  List<Object> get props => [trackId];
}

class UpdateTrackEvent extends TrackEvent {
  final Track track;

  const UpdateTrackEvent(this.track);

  @override
  List<Object> get props => [track];
}

class SetTrackLikeLevelEvent extends TrackEvent {
  final String trackId;
  final TrackLikeLevel level;

  const SetTrackLikeLevelEvent({required this.trackId, required this.level});

  @override
  List<Object> get props => [trackId, level];
}

class _TrackStreamErrored extends TrackEvent {
  final Object error;
  final StackTrace stackTrace;

  const _TrackStreamErrored(this.error, this.stackTrace);

  @override
  List<Object> get props => [error, stackTrace];
}
