import 'package:equatable/equatable.dart';
import 'package:owlsonic/layers/domain/entities/queue_entry_provenance.dart';
import 'package:owlsonic/layers/domain/entities/wave_session.dart';
import 'package:owlsonic/layers/domain/services/wave_scope.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';

class PlaybackSession extends Equatable {
  const PlaybackSession({
    required this.queueTrackIds,
    required this.currentQueuePosition,
    required this.position,
    required this.shuffleEnabled,
    required this.loopMode,
    required this.updatedAt,
    this.currentTrackId,
    this.queueItemIds,
    this.currentQueueItemId,
    this.queueProvenance,
    this.waveSession,
    this.waveScopeGeneration,
    this.waveOwner,
  });

  /// One entry per queue slot, in order. The same track may appear repeatedly.
  final List<String> queueTrackIds;

  /// Stable id of each slot, parallel to [queueTrackIds]. Null for a session
  /// that has not been through storage yet; storage assigns ids then.
  final List<String>? queueItemIds;
  final String? currentTrackId;

  /// Origin of each slot, parallel to [queueTrackIds]. Null means every slot
  /// is manual.
  final List<QueueEntryProvenance>? queueProvenance;

  /// The Wave that is still generating this queue, if any. Slots of an ended
  /// Wave keep their provenance but are not resumable.
  final WaveSession? waveSession;

  /// The `WaveScope` generation [waveSession] and [queueProvenance] were made
  /// under. A write whose generation is no longer current keeps the queue but
  /// not the Wave.
  final int? waveScopeGeneration;

  /// Who [waveSession] and [queueProvenance] belong to. A write that carries a
  /// Wave needs this and [waveScopeGeneration] to match the scope in force
  /// when it commits; without them (an unfenced writer) it keeps the queue
  /// but not the Wave.
  final WaveOwner? waveOwner;

  /// The slot being played. Null for sessions saved before slot ids existed.
  final String? currentQueueItemId;
  final int currentQueuePosition;
  final Duration position;
  final bool shuffleEnabled;
  final PlaybackLoopMode loopMode;
  final DateTime updatedAt;

  @override
  List<Object?> get props => [
    queueTrackIds,
    queueItemIds,
    currentTrackId,
    currentQueueItemId,
    queueProvenance,
    waveSession,
    waveScopeGeneration,
    waveOwner,
    currentQueuePosition,
    position,
    shuffleEnabled,
    loopMode,
    updatedAt,
  ];

  PlaybackSession copyWith({
    List<String>? queueTrackIds,
    Object? queueItemIds = _unset,
    Object? currentTrackId = _unset,
    Object? currentQueueItemId = _unset,
    Object? queueProvenance = _unset,
    Object? waveSession = _unset,
    Object? waveScopeGeneration = _unset,
    Object? waveOwner = _unset,
    int? currentQueuePosition,
    Duration? position,
    bool? shuffleEnabled,
    PlaybackLoopMode? loopMode,
    DateTime? updatedAt,
  }) {
    return PlaybackSession(
      queueTrackIds: queueTrackIds ?? this.queueTrackIds,
      queueItemIds: identical(queueItemIds, _unset)
          ? this.queueItemIds
          : queueItemIds as List<String>?,
      currentQueueItemId: identical(currentQueueItemId, _unset)
          ? this.currentQueueItemId
          : currentQueueItemId as String?,
      queueProvenance: identical(queueProvenance, _unset)
          ? this.queueProvenance
          : queueProvenance as List<QueueEntryProvenance>?,
      waveSession: identical(waveSession, _unset)
          ? this.waveSession
          : waveSession as WaveSession?,
      waveScopeGeneration: identical(waveScopeGeneration, _unset)
          ? this.waveScopeGeneration
          : waveScopeGeneration as int?,
      waveOwner: identical(waveOwner, _unset)
          ? this.waveOwner
          : waveOwner as WaveOwner?,
      currentTrackId: identical(currentTrackId, _unset)
          ? this.currentTrackId
          : currentTrackId as String?,
      currentQueuePosition: currentQueuePosition ?? this.currentQueuePosition,
      position: position ?? this.position,
      shuffleEnabled: shuffleEnabled ?? this.shuffleEnabled,
      loopMode: loopMode ?? this.loopMode,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

const _unset = Object();
