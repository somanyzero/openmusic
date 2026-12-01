part of 'player_bloc.dart';

enum WaveContinuationStatus { inactive, ready, generating, waiting }

class PlayerState extends Equatable {
  final Track? currentTrack;
  final List<Track> queue;
  final List<QueueEntryProvenance> queueProvenance;

  /// Stable id of each queue slot, parallel to [queue]. The same track can
  /// occupy several slots; reordering and shuffling keep each slot's id.
  final List<String> queueItemIds;
  final int currentIndex;
  final bool isPlaying;
  final double volume;
  final bool isLoading;
  final Duration position;
  final Duration duration;
  final bool isShuffleEnabled;
  final PlaybackLoopMode loopMode;
  final List<int>? shuffleIndices;
  final UiError? error;
  final bool isRestoring;
  final WaveSession? waveSession;
  final WaveContinuationStatus waveContinuationStatus;

  PlayerState({
    this.currentTrack,
    List<Track> queue = const [],
    this.currentIndex = 0,
    this.isPlaying = false,
    this.volume = 1,
    this.isLoading = false,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.isShuffleEnabled = false,
    this.loopMode = PlaybackLoopMode.off,
    this.shuffleIndices,
    this.error,
    this.isRestoring = false,
    this.waveSession,
    WaveContinuationStatus? waveContinuationStatus,
    bool? isWaveGenerating,
    List<QueueEntryProvenance>? queueProvenance,
    List<String>? queueItemIds,
  }) : waveContinuationStatus =
           waveContinuationStatus ??
           (isWaveGenerating == true
               ? WaveContinuationStatus.generating
               : null) ??
           (waveSession == null
               ? WaveContinuationStatus.inactive
               : WaveContinuationStatus.ready),
       queue = List.unmodifiable(queue),
       queueProvenance = List.unmodifiable(
         queueProvenance ??
             List.filled(queue.length, const QueueEntryProvenance.manual()),
       ),
       queueItemIds = List.unmodifiable(
         queueItemIds ?? _placeholderSlotIds(queue.length),
       ) {
    if (this.queueProvenance.length != this.queue.length) {
      throw ArgumentError(
        'queueProvenance length must match queue length '
        '(${this.queueProvenance.length} != ${this.queue.length})',
      );
    }
    if (this.queueItemIds.length != this.queue.length) {
      throw ArgumentError(
        'queueItemIds length must match queue length '
        '(${this.queueItemIds.length} != ${this.queue.length})',
      );
    }
  }

  const PlayerState._raw({
    required this.currentTrack,
    required this.queue,
    required this.queueProvenance,
    required this.queueItemIds,
    required this.currentIndex,
    required this.isPlaying,
    required this.volume,
    required this.isLoading,
    required this.position,
    required this.duration,
    required this.isShuffleEnabled,
    required this.loopMode,
    required this.shuffleIndices,
    required this.error,
    required this.isRestoring,
    required this.waveSession,
    required this.waveContinuationStatus,
  });

  /// Ids for a queue whose slots were not given any. Real queues always get
  /// theirs from the bloc; this keeps hand-built states valid.
  static List<String> _placeholderSlotIds(int length) => [
    for (var index = 0; index < length; index++) 'slot-$index',
  ];

  /// The slot being played, or null when there is no queue.
  String? get currentQueueItemId =>
      currentIndex >= 0 && currentIndex < queueItemIds.length
      ? queueItemIds[currentIndex]
      : null;

  bool get isWaveActive => waveSession != null;

  bool get isWaveGenerating =>
      waveContinuationStatus == WaveContinuationStatus.generating;

  bool get isWaveWaiting =>
      waveContinuationStatus == WaveContinuationStatus.waiting;

  @Deprecated('Use waveSession')
  MoodWaveSession? get moodWaveSession => waveSession;

  @Deprecated('Use isWaveActive')
  bool get isMoodWaveActive => waveSession?.source is MoodWaveSource;

  @Deprecated('Use isWaveGenerating')
  bool get isMoodWaveGenerating => isWaveGenerating;

  bool get hasNext {
    if (queue.length < 2) return false;
    if (loopMode == PlaybackLoopMode.all) return true;
    return _effectivePosition < queue.length - 1;
  }

  bool get hasPrev {
    if (queue.length < 2) return false;
    if (loopMode == PlaybackLoopMode.all) return true;
    return _effectivePosition > 0;
  }

  int get remainingQueueCount {
    return futureQueueIndices.length;
  }

  List<int> get futureQueueIndices {
    if (queue.isEmpty) return const [];
    final playbackOrder =
        isShuffleEnabled &&
            shuffleIndices != null &&
            shuffleIndices!.length == queue.length
        ? shuffleIndices!
        : List<int>.generate(queue.length, (index) => index);
    final position = playbackOrder.indexOf(currentIndex);
    final effectivePosition = position < 0 ? currentIndex : position;
    if (effectivePosition >= playbackOrder.length - 1) return const [];
    return List.unmodifiable(playbackOrder.sublist(effectivePosition + 1));
  }

  Set<String> get futureQueueTrackIds => {
    for (final index in futureQueueIndices)
      if (index >= 0 && index < queue.length) queue[index].id,
  };

  int get _effectivePosition {
    final indices = shuffleIndices;
    if (!isShuffleEnabled ||
        indices == null ||
        indices.length != queue.length) {
      return currentIndex;
    }
    final position = indices.indexOf(currentIndex);
    return position < 0 ? currentIndex : position;
  }

  double get progress => duration.inMilliseconds <= 0
      ? 0
      : (position.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0);

  @override
  List<Object?> get props => [
    position,
    duration,
    isPlaying,
    currentIndex,
    isLoading,
    volume,
    isShuffleEnabled,
    loopMode,
    isRestoring,
    waveContinuationStatus,
    currentTrack,
    error,
    waveSession,
    shuffleIndices,
    queue,
    queueProvenance,
    queueItemIds,
  ];

  PlayerState copyWith({
    Object? currentTrack = _unset,
    List<Track>? queue,
    List<QueueEntryProvenance>? queueProvenance,
    List<String>? queueItemIds,
    int? currentIndex,
    bool? isPlaying,
    double? volume,
    bool? isLoading,
    Duration? position,
    Duration? duration,
    bool? isShuffleEnabled,
    PlaybackLoopMode? loopMode,
    Object? shuffleIndices = _unset,
    Object? error = _unset,
    bool? isRestoring,
    Object? waveSession = _unset,
    WaveContinuationStatus? waveContinuationStatus,
    bool? isWaveGenerating,
  }) {
    final nextQueue = queue == null ? this.queue : List<Track>.unmodifiable(queue);
    final nextProvenance = queueProvenance != null
        ? List<QueueEntryProvenance>.unmodifiable(queueProvenance)
        : (queue == null
              ? this.queueProvenance
              : List<QueueEntryProvenance>.unmodifiable(
                  List.filled(
                    nextQueue.length,
                    const QueueEntryProvenance.manual(),
                  ),
                ));
    final nextItemIds = queueItemIds != null
        ? List<String>.unmodifiable(queueItemIds)
        : (queue == null
              ? this.queueItemIds
              : List<String>.unmodifiable(_placeholderSlotIds(nextQueue.length)));
    if (nextProvenance.length != nextQueue.length) {
      throw ArgumentError(
        'queueProvenance length must match queue length '
        '(${nextProvenance.length} != ${nextQueue.length})',
      );
    }
    if (nextItemIds.length != nextQueue.length) {
      throw ArgumentError(
        'queueItemIds length must match queue length '
        '(${nextItemIds.length} != ${nextQueue.length})',
      );
    }
    final nextWaveSession = identical(waveSession, _unset)
        ? this.waveSession
        : waveSession as WaveSession?;
    final nextWaveStatus =
        waveContinuationStatus ??
        (isWaveGenerating == true
            ? WaveContinuationStatus.generating
            : isWaveGenerating == false
            ? (nextWaveSession == null
                  ? WaveContinuationStatus.inactive
                  : WaveContinuationStatus.ready)
            : null) ??
        (identical(waveSession, _unset)
            ? this.waveContinuationStatus
            : waveSession == null
            ? WaveContinuationStatus.inactive
            : this.waveSession == null
            ? WaveContinuationStatus.ready
            : this.waveContinuationStatus);
    return PlayerState._raw(
      currentTrack: identical(currentTrack, _unset)
          ? this.currentTrack
          : currentTrack as Track?,
      queue: nextQueue,
      queueProvenance: nextProvenance,
      queueItemIds: nextItemIds,
      currentIndex: currentIndex ?? this.currentIndex,
      isPlaying: isPlaying ?? this.isPlaying,
      volume: volume ?? this.volume,
      isLoading: isLoading ?? this.isLoading,
      position: position ?? this.position,
      duration: duration ?? this.duration,
      isShuffleEnabled: isShuffleEnabled ?? this.isShuffleEnabled,
      loopMode: loopMode ?? this.loopMode,
      shuffleIndices: identical(shuffleIndices, _unset)
          ? this.shuffleIndices
          : shuffleIndices as List<int>?,
      error: identical(error, _unset) ? this.error : error as UiError?,
      isRestoring: isRestoring ?? this.isRestoring,
      waveSession: nextWaveSession,
      waveContinuationStatus: nextWaveStatus,
    );
  }
}

const _unset = Object();
