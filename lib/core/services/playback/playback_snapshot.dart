import 'package:equatable/equatable.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';

/// Transport actions the active engine offers to the system media session.
enum PlaybackAction { skipToPrevious, playPause, skipToNext, seek }

/// What the system media session shows for one queue item.
class PlaybackQueueEntry extends Equatable {
  const PlaybackQueueEntry({
    required this.id,
    required this.title,
    this.artist,
    this.album,
    this.artUri,
    this.duration,
  });

  final String id;
  final String title;
  final String? artist;
  final String? album;
  final Uri? artUri;
  final Duration? duration;

  @override
  List<Object?> get props => [id, title, artist, album, artUri, duration];
}

/// Read-only playback state for observers such as the system media session.
abstract interface class PlaybackStateSource {
  PlaybackSnapshot get snapshot;

  /// Emits a fresh snapshot whenever the engine reports a change. It does not
  /// replay: read [snapshot] for the current state.
  Stream<PlaybackSnapshot> get snapshots;
}

/// Engine-neutral view of the player state. [queue] and [current] only
/// project what the engine holds, in the engine's original (unshuffled)
/// order: in Phase 1b just_audio still owns the queue, and this is not a
/// second, authoritative one.
class PlaybackSnapshot extends Equatable {
  const PlaybackSnapshot({
    this.index,
    this.queue = const [],
    this.current,
    this.actions = const {
      PlaybackAction.skipToPrevious,
      PlaybackAction.playPause,
      PlaybackAction.skipToNext,
      PlaybackAction.seek,
    },
    this.queueLength = 0,
    this.playing = false,
    this.processing = PlaybackProcessingState.idle,
    this.position = Duration.zero,
    this.bufferedPosition = Duration.zero,
    this.duration,
    this.speed = 1,
    this.volume = 1,
    this.loopMode = PlaybackLoopMode.off,
    this.shuffleEnabled = false,
  });

  final int? index;
  final List<PlaybackQueueEntry> queue;

  /// The queue entry the engine is on; null when empty or untagged.
  final PlaybackQueueEntry? current;
  final Set<PlaybackAction> actions;
  final int queueLength;
  final bool playing;
  final PlaybackProcessingState processing;
  final Duration position;
  final Duration bufferedPosition;
  final Duration? duration;
  final double speed;
  final double volume;
  final PlaybackLoopMode loopMode;
  final bool shuffleEnabled;

  @override
  List<Object?> get props => [
    index,
    queue,
    current,
    actions,
    queueLength,
    playing,
    processing,
    position,
    bufferedPosition,
    duration,
    speed,
    volume,
    loopMode,
    shuffleEnabled,
  ];
}
