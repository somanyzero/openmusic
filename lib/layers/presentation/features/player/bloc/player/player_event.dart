part of 'player_bloc.dart';

// presentation/blocs/player/player_event.dart

sealed class PlayerEvent {}

class PlayerRestoreRequested extends PlayerEvent {}

class PlayerSessionFlushRequested extends PlayerEvent {}

// Публичные — вызываются из UI
class PlayerQueueSet extends PlayerEvent {
  final List<Track> tracks;
  final Track? startTrack;
  final bool autoPlay;
  PlayerQueueSet(this.tracks, {this.startTrack, this.autoPlay = true});
}

class PlayerMoodWaveStarted extends PlayerEvent {
  final double targetValence;
  final double targetArousal;
  final double radius;
  final MoodWaveMode mode;
  final bool autoPlay;

  PlayerMoodWaveStarted({
    required this.targetValence,
    required this.targetArousal,
    required this.radius,
    required this.mode,
    this.autoPlay = true,
  });
}

class PlayerTrackWaveStarted extends PlayerEvent {
  final Track track;
  final bool autoPlay;

  PlayerTrackWaveStarted({required this.track, this.autoPlay = true});
}

class PlayerArtistWaveStarted extends PlayerEvent {
  final String artistId;
  final String artistName;
  final String? imageUrl;
  final bool autoPlay;

  PlayerArtistWaveStarted({
    required this.artistId,
    required this.artistName,
    this.imageUrl,
    this.autoPlay = true,
  });
}

class PlayerWaveMoodSettingsUpdated extends PlayerEvent {
  final MoodWaveMode? mode;
  final double? radius;
  final double? targetValence;
  final double? targetArousal;

  PlayerWaveMoodSettingsUpdated({
    this.mode,
    this.radius,
    this.targetValence,
    this.targetArousal,
  });
}

final class PlayerWaveMixModeChanged extends PlayerEvent {}

class PlayerWaveStopped extends PlayerEvent {}

class PlayerWaveRetryRequested extends PlayerEvent {}

@Deprecated('Use PlayerWaveStopped')
class PlayerMoodWaveStopped extends PlayerEvent {}

/// Removes one queue slot; other slots of the same track stay.
class PlayerQueueItemRemoved extends PlayerEvent {
  final String queueItemId;
  PlayerQueueItemRemoved(this.queueItemId);
}

/// Moves the slot at [from] so it ends up at index [to].
class PlayerQueueItemMoved extends PlayerEvent {
  final int from;
  final int to;
  PlayerQueueItemMoved({required this.from, required this.to});
}

/// Appends tracks as new slots, even if they are already queued.
class PlayerTracksAppended extends PlayerEvent {
  final List<Track> tracks;
  PlayerTracksAppended(this.tracks);
}

/// Atomically inserts [tracks] right after the currently playing slot (or
/// starts playback as a new queue when the queue is empty).
class PlayerTracksQueuedNext extends PlayerEvent {
  final List<Track> tracks;
  PlayerTracksQueuedNext(this.tracks);
}

class PlayerTrackRemoved extends PlayerEvent {
  final String trackId;
  final Completer<void>? completer;

  PlayerTrackRemoved(this.trackId, {this.completer});
}

/// The signed-in account left (sign-out or another account): its private
/// cloud songs are taken out of the queue; local files and direct provider
/// songs stay.
class PlayerAccountLeft extends PlayerEvent {}

class PlayerPlayPauseToggled extends PlayerEvent {}

class PlayerSeeked extends PlayerEvent {
  final Duration position;
  PlayerSeeked(this.position);
}

class PlayerTrackSelected extends PlayerEvent {
  final int index;
  PlayerTrackSelected({required this.index});
}

class PlayerSkippedNext extends PlayerEvent {}

class PlayerSkippedPrevious extends PlayerEvent {}

class PlayerShuffleToggled extends PlayerEvent {}

class PlayerVolumeChanged extends PlayerEvent {
  PlayerVolumeChanged(this.volume);
  final double volume;
}

class PlayerRepeatCycled extends PlayerEvent {}

class PlayerErrorShown extends PlayerEvent {}

// Внутренние — только от стримов, UI не трогает
class _PlayerPositionUpdated extends PlayerEvent {
  final Duration position;
  final int? epoch;
  _PlayerPositionUpdated(this.position, {this.epoch});
}

class _PlayerDurationUpdated extends PlayerEvent {
  final Duration duration;
  final int? epoch;
  _PlayerDurationUpdated(this.duration, {this.epoch});
}

class _PlayerPlayingUpdated extends PlayerEvent {
  final bool playing;
  _PlayerPlayingUpdated(this.playing);
}

class _PlayerIndexUpdated extends PlayerEvent {
  final int index;
  final int? epoch;
  _PlayerIndexUpdated(this.index, {this.epoch});
}

class _PlayerProcessingUpdated extends PlayerEvent {
  final PlaybackProcessingState state;
  final int? epoch;
  _PlayerProcessingUpdated(this.state, {this.epoch});
}

class _PlayerPlaybackFailed extends PlayerEvent {
  final Object error;
  final StackTrace stackTrace;
  _PlayerPlaybackFailed(this.error, this.stackTrace);
}

/// Команда с экрана блокировки / наушников / Bluetooth. Приходит как обычное
/// событие, чтобы решение принималось на актуальном state, а не на том, каким
/// он был в момент нажатия.
class _PlayerSystemCommandReceived extends PlayerEvent {
  final PlaybackCommand command;
  _PlayerSystemCommandReceived(this.command);
}

/// The account context the active Wave belongs to ended (sign-out, another
/// account). Handled in order with every other event, on the state as it is.
class _PlayerWaveScopeEnded extends PlayerEvent {}

class _PlayerTrackRekeyed extends PlayerEvent {
  final String oldId;
  final String newId;
  _PlayerTrackRekeyed({required this.oldId, required this.newId});
}

class _PlayerExternalTracksDeleted extends PlayerEvent {
  final Set<String> trackIds;
  _PlayerExternalTracksDeleted(this.trackIds);
}
