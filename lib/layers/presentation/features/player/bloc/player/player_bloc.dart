import 'dart:async';
import 'dart:math';
import 'package:bloc/bloc.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart' show ValueListenable, VoidCallback;
import 'package:owlsonic/core/services/playback/playback_controller.dart'
    show PlayabilityFilterPort;
import 'package:owlsonic/core/telemetry/analytics_tracker.dart';
import 'package:owlsonic/core/services/recommendation/mood_wave_engine.dart';
import 'package:owlsonic/core/services/recommendation/wave_recommendation_engine.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/domain/entities/mood_wave.dart';
import 'package:owlsonic/layers/domain/entities/queue_entry_provenance.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/wave_session.dart';
import 'package:owlsonic/layers/domain/entities/listening_event.dart';
import 'package:owlsonic/layers/domain/entities/playback_session.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';
import 'package:owlsonic/layers/domain/repositories/listening_checkpoint_repository.dart';
import 'package:owlsonic/layers/domain/repositories/playback_command_bus.dart';
import 'package:owlsonic/layers/domain/repositories/playback_session_repository.dart';
import 'package:owlsonic/layers/domain/usecases/build_playback_queue_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/restore_playback_session_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/save_listening_summary_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/skip_track_use_case.dart';
import 'package:owlsonic/layers/domain/services/listening_tracker.dart';
import 'package:owlsonic/layers/domain/services/wave_scope.dart';
import 'package:owlsonic/layers/presentation/shared/models/ui_error.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/layers/domain/entities/playable_ref.dart';
import 'package:owlsonic/core/services/recommendation/unsaved_wave_source.dart';
import 'package:owlsonic/core/services/recommendation/wave_mix.dart';
import 'package:owlsonic/core/services/recommendation/wave_orchestrator.dart';

import 'package:uuid/uuid.dart';

part 'player_event.dart';
part 'player_state.dart';

class PlayerBloc extends Bloc<PlayerEvent, PlayerState> {
  final AudioPlayerPort _service;
  final SaveListeningSummaryUseCase _saveListeningSummary;
  final ListeningCheckpointRepository _checkpoints;
  final BuildPlaybackQueueUseCase _buildQueue;
  final RestorePlaybackSessionUseCase _restorePlayback;
  final PlaybackSessionRepository _sessions;
  final SkipTrackUseCase _skipTrack;
  final PlaybackCommandBus _commands;
  final ListeningTracker _listeningTracker;
  final WaveRecommendationEngine? _waveRecommendationEngine;
  final MoodWaveEngine? _moodWaveEngine;
  final UnsavedWaveSource? _unsavedWaveSource;
  final WaveMixMode Function()? _waveMixMode;
  final ValueListenable<WaveMixMode>? _waveMixModeListenable;
  VoidCallback? _waveMixModeListener;
  final Set<String> Function()? _waveBlockedIds;
  final bool Function(Track track)? _hasLocalUserFile;
  final bool Function(Track track)? _canPlayTrack;
  final void Function(
    Track track,
    Duration position,
    Duration? duration, {
    required bool completed,
  })?
  _onReportProgress;
  final void Function(Track track, Duration listened)? _onExternalPlayCompleted;

  late final WaveOrchestrator _waveOrchestrator = WaveOrchestrator(
    waveRecommendationEngine: _waveRecommendationEngine,
    moodWaveEngine: _moodWaveEngine,
    unsavedSource: _unsavedWaveSource,
    mixMode: _waveMixMode,
    blockedIds: _waveBlockedIds,
  );

  StreamSubscription? _commandSub;
  StreamSubscription? _positionSub;
  StreamSubscription? _durationSub;
  StreamSubscription? _playingSub;
  StreamSubscription? _indexSub;
  StreamSubscription? _processingSub;
  StreamSubscription<bool>? _signedInSub;
  StreamSubscription<({String oldId, String newId})>? _rekeyedSub;
  StreamSubscription<Set<String>>? _deletedTracksSub;

  /// Incremented before every queue-replacing or index-shifting engine call so
  /// stale engine events queued earlier on the event loop are ignored.
  int _queueEpoch = 0;

  Duration _listenedDuration = Duration.zero;
  Duration? _lastObservedPosition;
  String? _listeningTrackId;
  Duration _lastCheckpointedDuration = Duration.zero;
  Duration _lastTransitionPosition = Duration.zero;
  Future<void> _checkpointWrites = Future.value();
  Future<void> _sessionWrites = Future.value();
  Duration _lastSessionPosition = Duration.zero;
  bool _waveGenerationInFlight = false;
  bool _waveNextTransitionSkipped = false;
  bool _installingWaveQueue = false;
  Stopwatch? _playbackStartWatch;
  String? _playbackStartSource;
  final AnalyticsTracker _analytics;
  final String Function() _newQueueItemId;
  final String Function() _newWaveSessionId;
  final WaveScope _scope;

  /// The [WaveScope] generation the current Wave, and what is written for it,
  /// belongs to. Moves on only when [_PlayerWaveScopeEnded] is handled.
  int _waveGeneration = 0;
  WaveOwner? _waveOwner;
  StreamSubscription<int>? _scopeSub;
  final AccountScope? _accountScope;
  void Function(String?, String?)? _accountListener;

  PlayerBloc({
    required AudioPlayerPort service,
    required SaveListeningSummaryUseCase saveListeningSummary,
    required ListeningCheckpointRepository checkpoints,
    required BuildPlaybackQueueUseCase buildQueue,
    required RestorePlaybackSessionUseCase restorePlayback,
    required PlaybackSessionRepository sessions,
    required SkipTrackUseCase skipTrack,
    required PlaybackCommandBus commands,
    required ListeningTracker listeningTracker,
    required AnalyticsTracker analytics,
    WaveRecommendationEngine? waveRecommendationEngine,
    MoodWaveEngine? moodWaveEngine,
    UnsavedWaveSource? unsavedWaveSource,
    WaveMixMode Function()? waveMixMode,
    ValueListenable<WaveMixMode>? waveMixModeListenable,
    String Function()? newQueueItemId,
    String Function()? newWaveSessionId,
    WaveScope? waveScope,
    Set<String> Function()? waveBlockedIds,
    AccountScope? accountScope,
    Stream<bool>? signedInChanges,
    Stream<({String oldId, String newId})>? rekeyedTracks,
    Stream<Set<String>>? deletedTrackIds,
    bool Function(Track track)? hasLocalUserFile,
    bool Function(Track track)? canPlayTrack,
    void Function(
      Track track,
      Duration position,
      Duration? duration, {
      required bool completed,
    })?
    onReportProgress,
    void Function(Track track, Duration listened)? onExternalPlayCompleted,
  }) : _service = service,
       _accountScope = accountScope,
       _saveListeningSummary = saveListeningSummary,
       _checkpoints = checkpoints,
       _buildQueue = buildQueue,
       _restorePlayback = restorePlayback,
       _sessions = sessions,
       _skipTrack = skipTrack,
       _commands = commands,
       _listeningTracker = listeningTracker,
       _waveRecommendationEngine = waveRecommendationEngine,
       _moodWaveEngine = moodWaveEngine,
       _unsavedWaveSource = unsavedWaveSource,
       _waveMixMode =
           waveMixMode ??
           (waveMixModeListenable != null
               ? () => waveMixModeListenable.value
               : null),
       _waveMixModeListenable = waveMixModeListenable,
       _waveBlockedIds = waveBlockedIds,
       _hasLocalUserFile = hasLocalUserFile,
       _canPlayTrack = canPlayTrack,
       _onReportProgress = onReportProgress,
       _onExternalPlayCompleted = onExternalPlayCompleted,
       _analytics = analytics,
       _newQueueItemId = newQueueItemId ?? (() => const Uuid().v7()),
       _newWaveSessionId = newWaveSessionId ?? (() => const Uuid().v7()),
       _scope = waveScope ?? WaveScope(),
       super(PlayerState(isRestoring: true)) {
    on<PlayerEvent>(_onEvent, transformer: _sequential());
    _waveGeneration = _scope.generation;
    _waveOwner = _scope.owner;
    _scopeSub = _scope.changes.listen((_) {
      if (!isClosed) add(_PlayerWaveScopeEnded());
    });

    // The account that was signed in left: its private songs must neither
    // keep playing nor stay queued for whoever signs in next.
    _accountListener = (previous, next) {
      if (previous != null && !isClosed) add(PlayerAccountLeft());
    };
    _accountScope?.addListener(_accountListener!);

    if (_waveMixModeListenable != null) {
      var lastMode = _waveMixModeListenable.value;
      _waveMixModeListener = () {
        final nextMode = _waveMixModeListenable.value;
        if (nextMode == lastMode) return;
        lastMode = nextMode;
        if (!isClosed && state.waveSession != null) {
          add(PlayerWaveMixModeChanged());
        }
      };
      _waveMixModeListenable.addListener(_waveMixModeListener!);
    }

    _signedInSub = signedInChanges?.listen(
      (signedIn) {
        if (!signedIn && !isClosed) add(PlayerAccountLeft());
      },
      onError: (e, st) => AppLogger.log(
        '[PlayerBloc] signedInChanges error: $e, stackTrace: $st',
      ),
    );
    _rekeyedSub = rekeyedTracks?.listen(
      (pair) {
        if (!isClosed) {
          add(_PlayerTrackRekeyed(oldId: pair.oldId, newId: pair.newId));
        }
      },
      onError: (e, st) => AppLogger.log(
        '[PlayerBloc] rekeyedTracks error: $e, stackTrace: $st',
      ),
    );
    _deletedTracksSub = deletedTrackIds?.listen(
      (ids) {
        if (ids.isNotEmpty && !isClosed) {
          add(_PlayerExternalTracksDeleted(ids));
        }
      },
      onError: (e, st) => AppLogger.log(
        '[PlayerBloc] deletedTrackIds error: $e, stackTrace: $st',
      ),
    );

    _subscribe();
    add(PlayerRestoreRequested());
  }

  Future<void> _onEvent(PlayerEvent event, Emitter<PlayerState> emit) async {
    switch (event) {
      case PlayerRestoreRequested():
        await _onRestore(emit);
      case PlayerSessionFlushRequested():
        await _flushSession();
      case PlayerQueueSet():
        await _onQueueSet(event, emit);
      case PlayerMoodWaveStarted():
        await _onMoodWaveStarted(event, emit);
      case PlayerTrackWaveStarted():
        await _onTrackWaveStarted(event, emit);
      case PlayerArtistWaveStarted():
        await _onArtistWaveStarted(event, emit);
      case PlayerWaveMoodSettingsUpdated():
        await _onWaveMoodSettingsUpdated(event, emit);
      case PlayerWaveMixModeChanged():
        await _onWaveMixModeChanged(emit);
      case PlayerWaveStopped():
        await _onWaveStopped(emit);
      case PlayerWaveRetryRequested():
        await _retryWave(emit);
      case PlayerMoodWaveStopped():
        await _onWaveStopped(emit);
      case PlayerTrackRemoved():
        await _onTrackRemoved(event, emit);
      case PlayerAccountLeft():
        await _onAccountLeft(emit);
      case PlayerQueueItemRemoved():
        await _onQueueItemRemoved(event, emit);
      case PlayerQueueItemMoved():
        await _onQueueItemMoved(event, emit);
      case PlayerTracksAppended():
        await _onTracksAppended(event, emit);
      case PlayerTracksQueuedNext():
        await _onTracksQueuedNext(event, emit);
      case PlayerPlayPauseToggled():
        await _onPlayPause(event, emit);
      case PlayerSeeked():
        await _onSeeked(event, emit);
      case PlayerTrackSelected():
        await _onTrackSelected(event, emit);
      case PlayerSkippedNext():
        await _onSkip(SkipDirection.next, emit);
      case PlayerSkippedPrevious():
        await _onSkip(SkipDirection.previous, emit);
      case PlayerShuffleToggled():
        await _onShuffleToggle(event, emit);
      case PlayerVolumeChanged():
        final volume = event.volume.clamp(0.0, 1.0);
        await _service.setVolume(volume);
        emit(state.copyWith(volume: volume));
      case PlayerRepeatCycled():
        await _onRepeatCycle(event, emit);
      case PlayerErrorShown():
        emit(state.copyWith(error: null));
      case _PlayerPositionUpdated():
        _onPosition(event, emit);
      case _PlayerDurationUpdated():
        _onDuration(event, emit);
      case _PlayerPlayingUpdated():
        await _onPlaying(event, emit);
      case _PlayerIndexUpdated():
        await _onIndex(event, emit);
      case _PlayerProcessingUpdated():
        await _onProcessing(event, emit);
      case _PlayerPlaybackFailed():
        emit(
          state.copyWith(
            error: UiError.fromException(
              event.error,
              event.stackTrace,
              operation: 'player.start_playback',
            ),
          ),
        );
      case _PlayerSystemCommandReceived():
        await _onSystemCommand(event, emit);
      case _PlayerWaveScopeEnded():
        _onWaveScopeEnded(emit);
      case _PlayerTrackRekeyed():
        _onTrackRekeyed(event, emit);
      case _PlayerExternalTracksDeleted():
        await _onExternalTracksDeleted(event, emit);
    }
  }

  /// Системные команды переиспользуют те же обработчики, что и UI: политика
  /// переключения, учёт прослушанного и запись сессии не должны зависеть от
  /// того, откуда пришло нажатие.
  Future<void> _onSystemCommand(
    _PlayerSystemCommandReceived e,
    Emitter<PlayerState> emit,
  ) async {
    switch (e.command) {
      case PlayRequested():
        if (!state.isPlaying)
          await _onPlayPause(PlayerPlayPauseToggled(), emit);
      case PauseRequested():
        if (state.isPlaying) await _onPlayPause(PlayerPlayPauseToggled(), emit);
      case StopRequested():
        if (state.isPlaying) await _onPlayPause(PlayerPlayPauseToggled(), emit);
        await _flushSession();
      case SkipNextRequested():
        await _onSkip(SkipDirection.next, emit);
      case SkipPreviousRequested():
        await _onSkip(SkipDirection.previous, emit);
      case SeekRequested(:final position):
        await _onSeeked(PlayerSeeked(position), emit);
      case QueueItemRequested(:final index):
        await _onTrackSelected(PlayerTrackSelected(index: index), emit);
    }
  }

  Future<void> _onRestore(Emitter<PlayerState> emit) async {
    // A second request must not replace what the first one restored.
    if (!state.isRestoring) return;
    final stopwatch = Stopwatch()..start();
    final generation = _scope.generation;
    try {
      final restored = await _restorePlayback();
      if (restored == null) {
        emit(PlayerState(isRestoring: false));
        _logRestoreDuration(stopwatch);
        return;
      }
      final tracks = List<Track>.from(restored.tracks);
      final queueItemIds = List<String>.from(restored.queueItemIds);
      // A Wave read just before its account context ended is not resumed.
      final restoredWave = generation == _scope.generation
          ? restored.waveSession
          : null;
      final provenance = restoredWave == null && restored.waveSession != null
          ? [for (final _ in tracks) const QueueEntryProvenance.manual()]
          : List<QueueEntryProvenance>.from(restored.queueProvenance);
      _waveGeneration = _scope.generation;
      _waveOwner = _scope.owner;
      var startIndex = restored.startIndex;
      var position = restored.position;

      final filter =
          _canPlayTrack ??
          (_service is PlayabilityFilterPort
              ? (_service as PlayabilityFilterPort).canPlay
              : null);
      if (filter != null && tracks.isNotEmpty) {
        var removedAny = false;
        var removedCurrent = false;
        for (var i = tracks.length - 1; i >= 0; i--) {
          if (!tracks[i].isReadyToPlay || !filter(tracks[i])) {
            removedAny = true;
            if (i == startIndex) {
              removedCurrent = true;
            } else if (i < startIndex) {
              startIndex--;
            }
            tracks.removeAt(i);
            queueItemIds.removeAt(i);
            provenance.removeAt(i);
          }
        }
        if (tracks.isEmpty) {
          await _sessions.clear();
          emit(PlayerState(isRestoring: false));
          _logRestoreDuration(stopwatch);
          return;
        }
        startIndex = startIndex.clamp(0, tracks.length - 1);
        if (removedCurrent) position = Duration.zero;
        if (removedAny) {
          await _sessions.replace(
            PlaybackSession(
              queueTrackIds: tracks.map((track) => track.id).toList(),
              queueItemIds: List.of(queueItemIds),
              currentTrackId: tracks[startIndex].id,
              currentQueueItemId: queueItemIds[startIndex],
              queueProvenance: List.of(provenance),
              waveSession: restoredWave,
              waveScopeGeneration: _waveGeneration,
              waveOwner: _waveOwner,
              currentQueuePosition: startIndex,
              position: position,
              shuffleEnabled: restored.shuffleEnabled,
              loopMode: restored.loopMode,
              updatedAt: DateTime.now(),
            ),
          );
        }
      }

      while (tracks.isNotEmpty) {
        try {
          _queueEpoch++;
          await _service.setQueue(
            tracks,
            index: startIndex,
            initialPosition: position,
          );
          await _service.setLoopMode(restored.loopMode);
          await _service.setShuffleModeEnabled(restored.shuffleEnabled);
          await _service.pause();
          _lastSessionPosition = position;
          _resetListening(tracks[startIndex]);
          _lastTransitionPosition = position;
          _listeningTracker.synchronize(
            trackId: tracks[startIndex].id,
            position: position,
            listened: Duration.zero,
            duration: tracks[startIndex].duration,
            isPlaying: false,
          );
          final restoredState = PlayerState(
            currentTrack: tracks[startIndex],
            queue: tracks,
            queueItemIds: queueItemIds,
            queueProvenance: provenance,
            waveSession: restoredWave,
            currentIndex: startIndex,
            position: position,
            duration: tracks[startIndex].duration,
            isShuffleEnabled: restored.shuffleEnabled,
            loopMode: restored.loopMode,
            shuffleIndices: restored.shuffleEnabled
                ? _service.shuffleIndices
                : null,
            isRestoring: false,
          );
          // A restored Wave never regenerates by itself: with enough queue
          // left it is ready, otherwise it waits for a track change or retry.
          emit(
            restoredWave == null
                ? restoredState
                : restoredState.copyWith(
                    waveContinuationStatus:
                        restoredState.remainingQueueCount >
                            _waveOrchestrator.remainingQueueThreshold
                        ? WaveContinuationStatus.ready
                        : WaveContinuationStatus.waiting,
                  ),
          );
          // The stored Wave was dropped above; end it on disk as well.
          if (restoredWave == null && restored.waveSession != null) {
            _scheduleSessionWrite(replaceQueue: true);
          }
          _logRestoreDuration(stopwatch);
          return;
        } catch (error, stackTrace) {
          final badIndex = await _findUnplayableRestoreIndex(
            tracks,
            startIndex,
          );
          await AppLogger.log(
            '[PlayerBloc] Failed to restore track '
            '${tracks[badIndex].id}: $error, stackTrace: $stackTrace',
          );
          final droppedCurrent = badIndex == startIndex;
          if (badIndex < startIndex) {
            startIndex--;
          }
          tracks.removeAt(badIndex);
          queueItemIds.removeAt(badIndex);
          provenance.removeAt(badIndex);
          if (tracks.isEmpty) break;
          startIndex = min(startIndex, tracks.length - 1);
          if (droppedCurrent) position = Duration.zero;
          await _sessions.replace(
            PlaybackSession(
              queueTrackIds: tracks.map((track) => track.id).toList(),
              queueItemIds: List.of(queueItemIds),
              currentTrackId: tracks[startIndex].id,
              currentQueueItemId: queueItemIds[startIndex],
              queueProvenance: List.of(provenance),
              waveSession: restoredWave,
              waveScopeGeneration: _waveGeneration,
              waveOwner: _waveOwner,
              currentQueuePosition: startIndex,
              position: position,
              shuffleEnabled: restored.shuffleEnabled,
              loopMode: restored.loopMode,
              updatedAt: DateTime.now(),
            ),
          );
        }
      }
      await _sessions.clear();
    } catch (error, stackTrace) {
      await AppLogger.log(
        '[PlayerBloc] Error restoring playback session: '
        '$error, stackTrace: $stackTrace',
      );
    }
    emit(PlayerState(isRestoring: false));
    _logRestoreDuration(stopwatch);
  }

  /// Pinpoints which item in [tracks] caused `_service.setQueue` to fail so an
  /// unplayable item elsewhere in the queue never evicts [startIndex].
  Future<int> _findUnplayableRestoreIndex(
    List<Track> tracks,
    int startIndex,
  ) async {
    if (tracks.length <= 1) return 0;
    try {
      _queueEpoch++;
      await _service.setQueue([tracks[startIndex]]);
    } on Object {
      return startIndex;
    }
    var low = 0;
    var high = tracks.length - 1;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      var leftFailed = false;
      try {
        _queueEpoch++;
        await _service.setQueue(tracks.sublist(low, mid + 1));
      } on Object {
        leftFailed = true;
      }
      if (leftFailed) {
        high = mid;
      } else {
        low = mid + 1;
      }
    }
    return low;
  }

  void _logRestoreDuration(Stopwatch stopwatch) {
    stopwatch.stop();
    unawaited(
      AppLogger.info(
        'Player session restore: ${stopwatch.elapsedMilliseconds} ms',
        operation: 'startup.player_restore',
      ),
    );
  }

  void _subscribe() {
    _commandSub = _commands.commands.listen(
      (command) {
        if (!isClosed) add(_PlayerSystemCommandReceived(command));
      },
      onError: (e, st) =>
          AppLogger.log('[PlayerBloc] command bus error: $e, stackTrace: $st'),
    );
    _positionSub = _service.positionStream.listen(
      (pos) {
        if (!isClosed) add(_PlayerPositionUpdated(pos, epoch: _queueEpoch));
      },
      onError: (e, st) => AppLogger.log(
        '[PlayerBloc] positionStream error: $e, stackTrace: $st',
      ),
    );
    _durationSub = _service.durationStream
        .where((d) => d != null && d > Duration.zero)
        .listen(
          (dur) {
            if (!isClosed) {
              add(_PlayerDurationUpdated(dur!, epoch: _queueEpoch));
            }
          },
          onError: (e, st) => AppLogger.log(
            '[PlayerBloc] durationStream error: $e, stackTrace: $st',
          ),
        );

    _playingSub = _service.playingStream.listen(
      (playing) {
        if (!isClosed) add(_PlayerPlayingUpdated(playing));
      },
      onError: (e, st) => AppLogger.log(
        '[PlayerBloc] playingStream error: $e, stackTrace: $st',
      ),
    );
    _indexSub = _service.indexStream.listen(
      (index) {
        if (index != null && !isClosed) {
          add(_PlayerIndexUpdated(index, epoch: _queueEpoch));
        }
      },
      onError: (e, st) =>
          AppLogger.log('[PlayerBloc] indexStream error: $e, stackTrace: $st'),
    );
    _processingSub = _service.processingStream.listen(
      (ps) {
        if (!isClosed) add(_PlayerProcessingUpdated(ps, epoch: _queueEpoch));
      },
      onError: (e, st) => AppLogger.log(
        '[PlayerBloc] processingStream error: $e, stackTrace: $st',
      ),
    );
  }

  static bool _sameQueueTrackIds(List<Track> a, List<Track> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].id != b[i].id) return false;
    }
    return true;
  }

  Future<bool> _onQueueSet(
    PlayerQueueSet e,
    Emitter<PlayerState> emit, {
    WaveSession? installWave,
  }) async {
    if (state.waveSession != null && !_installingWaveQueue) {
      emit(
        state.copyWith(
          waveSession: null,
          waveContinuationStatus: WaveContinuationStatus.inactive,
        ),
      );
    }
    try {
      final previousTrack = state.currentTrack;
      final previousPosition = _lastTransitionPosition;
      final previousListened = _listenedDuration;
      final previousDuration = _effectiveDuration(previousTrack);
      if (previousTrack != null) {
        _reportProgress(
          previousTrack,
          previousPosition,
          duration: previousDuration,
          completed: _isCompletedPosition(previousPosition, previousDuration),
        );
      }
      await _recordCurrentPlay(
        completed: _isCompletedPosition(previousPosition, previousDuration),
      );
      final queue = _buildQueue(e.tracks, startTrack: e.startTrack);
      if (queue.isEmpty) {
        _queueEpoch++;
        await _service.clearQueue();
        _resetListening(null);
        _listeningTracker.synchronize(
          trackId: null,
          position: Duration.zero,
          listened: Duration.zero,
          duration: Duration.zero,
          isPlaying: false,
        );
        _lastSessionPosition = Duration.zero;
        emit(
          state.copyWith(
            queue: const [],
            queueProvenance: const [],
            queueItemIds: const [],
            currentIndex: 0,
            currentTrack: null,
            isPlaying: false,
            isLoading: false,
            position: Duration.zero,
            duration: Duration.zero,
            shuffleIndices: null,
          ),
        );
        _scheduleSessionWrite(replaceQueue: true, position: Duration.zero);
        return true;
      }
      if (installWave == null &&
          state.waveSession == null &&
          queue.tracks.length > 25 &&
          _sameQueueTrackIds(state.queue, queue.tracks)) {
        await _onTrackSelected(
          PlayerTrackSelected(index: queue.startIndex),
          emit,
        );
        return true;
      }
      _queueEpoch++;
      final nextTrack = queue.tracks[queue.startIndex];
      _beginPlaybackTimer(nextTrack);
      emit(
        state.copyWith(
          currentTrack: nextTrack,
          isLoading: true,
          position: Duration.zero,
          duration: nextTrack.duration,
        ),
      );
      await _service.setQueue(queue.tracks, index: queue.startIndex);
      if (e.autoPlay) _startPlayback();
      emit(
        state.copyWith(
          queue: queue.tracks,
          queueItemIds: [for (final _ in queue.tracks) _newQueueItemId()],
          // The slots and the Wave that made them are stored together.
          queueProvenance: installWave == null
              ? null
              : List.filled(
                  queue.tracks.length,
                  QueueEntryProvenance.wave(installWave.id),
                ),
          waveSession: installWave ?? state.waveSession,
          currentIndex: queue.startIndex,
          currentTrack: nextTrack,
          position: Duration.zero,
          duration: nextTrack.duration,
          shuffleIndices: state.isShuffleEnabled
              ? _service.shuffleIndices
              : null,
        ),
      );
      _resetListening(nextTrack);
      _lastSessionPosition = Duration.zero;
      _scheduleSessionWrite(replaceQueue: true, position: Duration.zero);
      if (previousTrack != null && previousTrack.id != nextTrack.id) {
        await _recordListening(
          _listeningTracker.trackChanged(
            previousTrackId: previousTrack.id,
            trackId: nextTrack.id,
            previousPosition: previousPosition,
            previousListened: previousListened,
            previousDuration: previousDuration,
            duration: nextTrack.duration,
            isPlaying: state.isPlaying,
            forcedReason: ListeningTransitionReason.queueSelection,
          ),
        );
      } else if (previousTrack != null) {
        await _recordListening(
          _listeningTracker.replayConfirmed(
            trackId: nextTrack.id,
            listened: previousListened,
            duration: nextTrack.duration,
            reason: ListeningTransitionReason.queueSelection,
          ),
        );
      } else {
        _listeningTracker.synchronize(
          trackId: nextTrack.id,
          position: Duration.zero,
          listened: Duration.zero,
          duration: nextTrack.duration,
          isPlaying: state.isPlaying,
        );
      }
      return true;
    } catch (e, st) {
      AppLogger.log('[PlayerBloc._onQueueSet] Error: $e, stackTrace: $st');
      emit(
        state.copyWith(
          error: UiError.fromException(e, st, operation: 'player.set_queue'),
        ),
      );
      return false;
    }
  }

  Future<void> _onMoodWaveStarted(
    PlayerMoodWaveStarted event,
    Emitter<PlayerState> emit,
  ) async {
    await _startWave(
      WaveSession.startMood(
        id: _newWaveSessionId(),
        targetValence: event.targetValence,
        targetArousal: event.targetArousal,
        radius: event.radius,
        mode: event.mode,
        seedTrackId: state.currentTrack?.id,
        seedAudioRevision: state.currentTrack?.audioRevision,
      ),
      autoPlay: event.autoPlay,
      emit: emit,
    );
  }

  Future<void> _onTrackWaveStarted(
    PlayerTrackWaveStarted event,
    Emitter<PlayerState> emit,
  ) async {
    await _startWave(
      WaveSession.startTrack(
        id: _newWaveSessionId(),
        trackId: event.track.id,
        trackTitle: event.track.title,
        imageUrl: event.track.imageUrl,
        seedAudioRevision: event.track.audioRevision,
      ),
      autoPlay: event.autoPlay,
      emit: emit,
    );
  }

  Future<void> _onArtistWaveStarted(
    PlayerArtistWaveStarted event,
    Emitter<PlayerState> emit,
  ) async {
    await _startWave(
      WaveSession.startArtist(
        id: _newWaveSessionId(),
        artistId: event.artistId,
        artistName: event.artistName,
        imageUrl: event.imageUrl,
      ),
      autoPlay: event.autoPlay,
      emit: emit,
    );
  }

  Future<void> _onWaveMoodSettingsUpdated(
    PlayerWaveMoodSettingsUpdated event,
    Emitter<PlayerState> emit,
  ) async {
    final session = state.waveSession;
    if (session == null || session.source is! MoodWaveSource) return;
    final wasWaiting = state.isWaveWaiting;
    final source = session.source as MoodWaveSource;
    final targetChanged =
        event.targetValence != null || event.targetArousal != null;
    final userTarget = targetChanged
        ? MoodPoint(
            valence: event.targetValence ?? source.userTarget.valence,
            arousal: event.targetArousal ?? source.userTarget.arousal,
          )
        : null;
    emit(
      state.copyWith(
        waveSession: session.updateMoodSettings(
          userTarget: userTarget,
          radius: event.radius,
          mode: event.mode,
        ),
      ),
    );
    _scheduleSessionWrite(replaceQueue: true);
    if (wasWaiting &&
        state.remainingQueueCount <=
            _waveOrchestrator.remainingQueueThreshold) {
      await _retryWave(emit);
    }
  }

  Future<void> _onWaveMixModeChanged(Emitter<PlayerState> emit) async {
    final session = state.waveSession;
    if (session == null) return;
    final removedIds = await _removeFutureWaveEntries(session.id, emit);
    var currentSession = state.waveSession;
    if (currentSession == null) return;
    if (removedIds.isNotEmpty) {
      final retained = <String>{
        ...currentSession.recentTrackIds,
        for (final track in state.queue) track.id,
      };
      final unoffered = removedIds.difference(retained);
      if (unoffered.isNotEmpty) {
        currentSession = currentSession.copyWith(
          cycleTrackIds: currentSession.cycleTrackIds.difference(unoffered),
        );
        emit(state.copyWith(waveSession: currentSession));
      }
    }
    if (!_waveOrchestrator.canGenerate(currentSession) ||
        _waveGenerationInFlight) {
      return;
    }
    await _runWaveGeneration(
      currentSession,
      autoPlay: state.isPlaying,
      replaceQueue: state.queue.isEmpty,
      emit: emit,
    );
  }

  /// Drops the Wave and the Wave marks of the queue; the queue itself, the
  /// playing slot and the position are untouched.
  void _onWaveScopeEnded(Emitter<PlayerState> emit) {
    _waveGeneration = _scope.generation;
    _waveOwner = _scope.owner;
    final marked = state.queueProvenance.any(
      (entry) => entry.origin == QueueEntryOrigin.wave,
    );
    if (state.waveSession == null && !marked) return;
    emit(
      state.copyWith(
        waveSession: null,
        waveContinuationStatus: WaveContinuationStatus.inactive,
        queueProvenance: List.filled(
          state.queue.length,
          const QueueEntryProvenance.manual(),
        ),
      ),
    );
    if (!state.isRestoring) _scheduleSessionWrite(replaceQueue: true);
  }

  Future<void> _onWaveStopped(Emitter<PlayerState> emit) async {
    final sessionId = state.waveSession?.id;
    // Ended first, so the write that drops the future entries also ends the
    // Wave; a stop is never half stored.
    emit(
      state.copyWith(
        waveSession: null,
        waveContinuationStatus: WaveContinuationStatus.inactive,
      ),
    );
    if (sessionId != null) {
      await _removeFutureWaveEntries(sessionId, emit);
      _scheduleSessionWrite(replaceQueue: true);
    }
  }

  Future<void> _startWave(
    WaveSession initialSession, {
    required bool autoPlay,
    required Emitter<PlayerState> emit,
  }) async {
    if (!_waveOrchestrator.canGenerate(initialSession) ||
        _waveGenerationInFlight)
      return;
    try {
      final oldSessionId = state.waveSession?.id;
      if (oldSessionId != null) {
        await _removeFutureWaveEntries(oldSessionId, emit);
      }

      String sourceName;
      if (initialSession.source is MoodWaveSource) {
        sourceName = 'mood';
      } else if (initialSession.source is TrackWaveSource) {
        sourceName = 'track';
      } else if (initialSession.source is ArtistWaveSource) {
        sourceName = 'artist';
      } else {
        sourceName = 'unknown';
      }

      _waveGeneration = _scope.generation;
      _waveOwner = _scope.owner;
      final waveStopwatch = Stopwatch()..start();
      final mixModeName = _waveOrchestrator.activeMixMode.name;
      final waveModeName = sourceName == 'unknown' ? 'default' : sourceName;
      emit(
        state.copyWith(
          waveSession: initialSession,
          waveContinuationStatus: WaveContinuationStatus.generating,
        ),
      );
      await _runWaveGeneration(
        initialSession,
        autoPlay: autoPlay,
        replaceQueue: true,
        emit: emit,
      );
      waveStopwatch.stop();
      if (state.waveContinuationStatus == WaveContinuationStatus.ready) {
        AppLogger.event(
          'wave.started',
          message: 'Wave started ($waveModeName / $mixModeName)',
          durationMs: waveStopwatch.elapsedMilliseconds,
          fields: {
            'wave_mode': waveModeName,
            'mix_mode': mixModeName,
            'queue_length': state.queue.length,
          },
        );
        unawaited(
          _analytics.logEvent(
            'wave_started',
            properties: {
              'wave_mode': waveModeName,
              'mix_mode': mixModeName,
              'duration_ms': waveStopwatch.elapsedMilliseconds,
              'item_count': state.queue.length,
            },
          ),
        );
      } else if (state.waveContinuationStatus == WaveContinuationStatus.waiting) {
        await AppLogger.warning(
          'Wave produced empty batch ($waveModeName / $mixModeName)',
          operation: 'wave.empty',
          durationMs: waveStopwatch.elapsedMilliseconds,
          fields: {'wave_mode': waveModeName, 'mix_mode': mixModeName},
        );
        unawaited(
          _analytics.logEvent(
            'wave_empty',
            properties: {
              'wave_mode': waveModeName,
              'mix_mode': mixModeName,
              'duration_ms': waveStopwatch.elapsedMilliseconds,
            },
          ),
        );
      }
    } catch (error, stackTrace) {
      final uiError = UiError.fromException(
        error,
        stackTrace,
        operation: 'player.start_wave',
      );
      await AppLogger.captureException(
        error,
        stackTrace,
        operation: 'wave.start_failed',
        message: 'Error starting Wave: $error',
        occurrenceId: uiError.occurrenceId,
      );
      unawaited(
        _analytics.logEvent(
          'wave_failed',
          properties: {'error_category': 'unknown'},
        ),
      );
      emit(
        state.copyWith(
          waveSession: initialSession,
          waveContinuationStatus: WaveContinuationStatus.waiting,
          error: uiError,
        ),
      );
    }
  }

  Future<void> _continueWaveIfNeeded(Emitter<PlayerState> emit) async {
    final session = state.waveSession;
    if (session == null ||
        !_waveOrchestrator.canGenerate(session) ||
        state.remainingQueueCount > _waveOrchestrator.remainingQueueThreshold ||
        _waveGenerationInFlight) {
      return;
    }
    await _runWaveGeneration(
      session,
      autoPlay: false,
      replaceQueue: false,
      emit: emit,
    );
  }

  Future<void> _retryWave(Emitter<PlayerState> emit) async {
    final session = state.waveSession;
    if (session == null || _waveGenerationInFlight) return;
    if (state.remainingQueueCount > _waveOrchestrator.remainingQueueThreshold) {
      emit(
        state.copyWith(waveContinuationStatus: WaveContinuationStatus.ready),
      );
      return;
    }
    await _runWaveGeneration(
      session,
      autoPlay: false,
      replaceQueue: false,
      emit: emit,
    );
  }

  Future<void> _runWaveGeneration(
    WaveSession session, {
    required bool autoPlay,
    required bool replaceQueue,
    required Emitter<PlayerState> emit,
  }) async {
    _waveGenerationInFlight = true;
    final generation = _waveGeneration;
    emit(
      state.copyWith(waveContinuationStatus: WaveContinuationStatus.generating),
    );
    try {
      final batch = await _waveOrchestrator.generateWaveWithFallback(
        session,
        currentTrackId: state.currentTrack?.id,
        futureQueueTrackIds: state.futureQueueTrackIds,
        excludeFutureQueue: !replaceQueue,
      );
      // The account context may have ended while this was computed. Checked
      // here, where the result would be applied; the pending
      // _PlayerWaveScopeEnded then clears the Wave.
      if (generation != _scope.generation) return;
      if (batch == null || batch.isEmpty) {
        emit(
          state.copyWith(
            waveSession: batch?.session ?? session,
            waveContinuationStatus: WaveContinuationStatus.waiting,
          ),
        );
        _scheduleSessionWrite(replaceQueue: true);
        return;
      }
      final queuedIds = <String>{
        if (!replaceQueue) ...state.futureQueueTrackIds,
        ?state.currentTrack?.id,
      };
      final appended = <Track>[];
      for (final track in batch.tracks) {
        if (queuedIds.add(track.id)) appended.add(track);
      }
      if (appended.isEmpty) {
        emit(
          state.copyWith(
            waveSession: batch.session,
            waveContinuationStatus: WaveContinuationStatus.waiting,
          ),
        );
        _scheduleSessionWrite(replaceQueue: true);
        return;
      }
      if (replaceQueue || state.queue.isEmpty || state.currentTrack == null) {
        _installingWaveQueue = true;
        final bool installed;
        try {
          installed = await _onQueueSet(
            PlayerQueueSet(appended, autoPlay: autoPlay),
            emit,
            installWave: batch.session,
          );
        } finally {
          _installingWaveQueue = false;
        }
        if (!installed) {
          emit(
            state.copyWith(
              waveSession: batch.session,
              waveContinuationStatus: WaveContinuationStatus.waiting,
            ),
          );
          _scheduleSessionWrite(replaceQueue: true);
          return;
        }
        emit(
          state.copyWith(
            queueProvenance: List.filled(
              state.queue.length,
              QueueEntryProvenance.wave(batch.session.id),
            ),
            waveSession: batch.session,
            waveContinuationStatus: WaveContinuationStatus.ready,
          ),
        );
      } else {
        await _appendWaveBatch(appended, batch.session, emit);
        if (autoPlay && !state.isPlaying) _startPlayback();
      }
    } catch (error, stackTrace) {
      await AppLogger.log(
        '[PlayerBloc] Error continuing Wave: '
        '$error, stackTrace: $stackTrace',
      );
      emit(
        state.copyWith(
          waveContinuationStatus: WaveContinuationStatus.waiting,
          error: UiError.fromException(
            error,
            stackTrace,
            operation: 'player.continue_wave',
          ),
        ),
      );
    } finally {
      _waveGenerationInFlight = false;
    }
  }

  Future<void> _appendWaveBatch(
    List<Track> tracks,
    WaveSession session,
    Emitter<PlayerState> emit,
  ) async {
    await _service.appendQueue(tracks);
    emit(
      state.copyWith(
        queue: [...state.queue, ...tracks],
        queueProvenance: [
          ...state.queueProvenance,
          ...List.filled(tracks.length, QueueEntryProvenance.wave(session.id)),
        ],
        queueItemIds: [
          ...state.queueItemIds,
          for (final _ in tracks) _newQueueItemId(),
        ],
        shuffleIndices: state.isShuffleEnabled ? _service.shuffleIndices : null,
        waveSession: session,
        waveContinuationStatus: WaveContinuationStatus.ready,
      ),
    );
    _scheduleSessionWrite(replaceQueue: true);
  }

  Future<Set<String>> _removeFutureWaveEntries(
    String sessionId,
    Emitter<PlayerState> emit,
  ) async {
    final indices = <int>[];
    for (final index in state.futureQueueIndices) {
      if (state.queueProvenance[index].belongsToWave(sessionId)) {
        indices.add(index);
      }
    }
    if (indices.isEmpty) return const {};
    indices.sort();
    final removedIds = {for (final index in indices) state.queue[index].id};
    final removedBeforeCurrent = indices
        .where((index) => index < state.currentIndex)
        .length;
    _queueEpoch++;
    await _service.removeQueueItemsAt(indices);
    final queue = List<Track>.of(state.queue);
    final provenance = List<QueueEntryProvenance>.of(state.queueProvenance);
    final itemIds = List<String>.of(state.queueItemIds);
    for (final index in indices.reversed) {
      queue.removeAt(index);
      provenance.removeAt(index);
      itemIds.removeAt(index);
    }
    emit(
      state.copyWith(
        queue: queue,
        queueProvenance: provenance,
        queueItemIds: itemIds,
        currentIndex: state.currentIndex - removedBeforeCurrent,
        shuffleIndices: state.isShuffleEnabled ? _service.shuffleIndices : null,
      ),
    );
    _scheduleSessionWrite(replaceQueue: true);
    return removedIds;
  }

  Future<void> _onAccountLeft(Emitter<PlayerState> emit) async {
    if (state.queue.isEmpty) return;
    final removedIndices = <int>{};
    List<Track>? convertedQueue;

    for (var index = 0; index < state.queue.length; index++) {
      final track = state.queue[index];
      if (isProviderItemId(track.id) || isSharedAssetId(track.id)) {
        removedIndices.add(index);
      } else if (track.isCloudTrack && !isVirtualPlayableId(track.id)) {
        final keepAsLocal =
            track.filePath != null &&
            track.filePath!.isNotEmpty &&
            (_hasLocalUserFile?.call(track) ?? false);
        if (keepAsLocal) {
          convertedQueue ??= List<Track>.of(state.queue);
          convertedQueue[index] = track.copyWith(
            source: Source(
              type: SourceType.localFile,
              originalUrl: track.filePath!,
            ),
          );
        } else {
          removedIndices.add(index);
        }
      }
    }

    if (convertedQueue != null) {
      final updatedCurrent =
          state.currentIndex >= 0 && state.currentIndex < convertedQueue.length
          ? convertedQueue[state.currentIndex]
          : state.currentTrack;
      emit(
        state.copyWith(
          queue: convertedQueue,
          queueProvenance: state.queueProvenance,
          queueItemIds: state.queueItemIds,
          currentTrack: updatedCurrent,
        ),
      );
      if (removedIndices.isEmpty) {
        _scheduleSessionWrite(replaceQueue: true);
        return;
      }
    }

    await _removeQueueEntries(removedIndices, emit);
  }

  void _onTrackRekeyed(_PlayerTrackRekeyed e, Emitter<PlayerState> emit) {
    if (e.oldId == e.newId || e.newId.isEmpty) return;
    var changed = false;
    List<Track>? nextQueue;
    for (var i = 0; i < state.queue.length; i++) {
      final track = state.queue[i];
      if (track.id == e.oldId) {
        nextQueue ??= List<Track>.of(state.queue);
        nextQueue[i] = track.copyWith(id: e.newId);
        changed = true;
      }
    }
    var nextCurrent = state.currentTrack;
    if (nextCurrent != null && nextCurrent.id == e.oldId) {
      nextCurrent = nextCurrent.copyWith(id: e.newId);
      changed = true;
    }
    if (_listeningTrackId == e.oldId) {
      _listeningTrackId = e.newId;
      _listeningTracker.synchronize(
        trackId: e.newId,
        position: state.position,
        listened: _listenedDuration,
        duration: _effectiveDuration(nextCurrent),
        isPlaying: state.isPlaying,
      );
    }
    var nextWave = state.waveSession;
    if (nextWave != null) {
      final rekeyedWave = _rekeyWaveSession(nextWave, e.oldId, e.newId);
      if (rekeyedWave != nextWave) {
        nextWave = rekeyedWave;
        changed = true;
      }
    }
    if (!changed) return;
    emit(
      state.copyWith(
        queue: nextQueue,
        queueProvenance: nextQueue == null ? null : state.queueProvenance,
        queueItemIds: nextQueue == null ? null : state.queueItemIds,
        currentTrack: nextCurrent,
        waveSession: nextWave,
      ),
    );
    if (!state.isRestoring) {
      _scheduleSessionWrite(replaceQueue: true);
    }
  }

  static WaveSession _rekeyWaveSession(
    WaveSession session,
    String oldId,
    String newId,
  ) {
    String swap(String id) => id == oldId ? newId : id;
    final seedChanged = session.seedTrackId == oldId;
    final recentChanged = session.recentTrackIds.contains(oldId);
    final profileChanged = session.profileTrackIds.contains(oldId);
    final cycleChanged = session.cycleTrackIds.contains(oldId);
    var source = session.source;
    var sourceChanged = false;
    if (source is TrackWaveSource && source.trackId == oldId) {
      source = TrackWaveSource(
        trackId: newId,
        trackTitle: source.trackTitle,
        imageUrl: source.imageUrl,
        seedAudioRevision: source.seedAudioRevision,
      );
      sourceChanged = true;
    } else if (source is ArtistWaveSource &&
        (source.globalProfileTrackIds.contains(oldId) ||
            source.representativeTrackIds.contains(oldId))) {
      source = source.copyWith(
        globalProfileTrackIds: source.globalProfileTrackIds.map(swap).toList(),
        representativeTrackIds: source.representativeTrackIds
            .map(swap)
            .toList(),
      );
      sourceChanged = true;
    }
    if (!seedChanged &&
        !recentChanged &&
        !profileChanged &&
        !cycleChanged &&
        !sourceChanged) {
      return session;
    }
    return WaveSession.restore(
      id: session.id,
      source: source,
      startedAt: session.startedAt,
      seedTrackId: seedChanged ? newId : session.seedTrackId,
      seedAudioRevision: session.seedAudioRevision,
      recentTrackIds: recentChanged
          ? session.recentTrackIds.map(swap).toList()
          : session.recentTrackIds,
      profileTrackIds: profileChanged
          ? session.profileTrackIds.map(swap).toList()
          : session.profileTrackIds,
      cycleTrackIds: cycleChanged
          ? session.cycleTrackIds.map(swap).toSet()
          : session.cycleTrackIds,
      generationCount: session.generationCount,
    );
  }

  Future<void> _onExternalTracksDeleted(
    _PlayerExternalTracksDeleted e,
    Emitter<PlayerState> emit,
  ) async {
    if (e.trackIds.isEmpty || state.queue.isEmpty) return;
    await _removeQueueEntries({
      for (var index = 0; index < state.queue.length; index++)
        if (e.trackIds.contains(state.queue[index].id)) index,
    }, emit);
  }

  Future<void> _onTrackRemoved(
    PlayerTrackRemoved e,
    Emitter<PlayerState> emit,
  ) async {
    try {
      await _removeTrackFromPlayback(e.trackId, emit);
      _completeTrackRemoval(e);
    } catch (error, stackTrace) {
      await AppLogger.log(
        '[PlayerBloc._onTrackRemoved] Error removing ${e.trackId}: '
        '$error, stackTrace: $stackTrace',
      );
      _completeTrackRemoval(e, error: error, stackTrace: stackTrace);
      emit(
        state.copyWith(
          error: UiError.fromException(
            error,
            stackTrace,
            operation: 'player.remove_track',
          ),
        ),
      );
    }
  }

  Future<void> _removeTrackFromPlayback(
    String trackId,
    Emitter<PlayerState> emit,
  ) async {
    await _removeQueueEntries({
      for (var index = 0; index < state.queue.length; index++)
        if (state.queue[index].id == trackId) index,
    }, emit);
  }

  /// Removes the given queue slots. When the currently playing slot stays,
  /// removes only the dropped indices from the engine so playback continues
  /// gaplessly without stopping or re-buffering.
  Future<void> _removeQueueEntries(
    Set<int> removedIndices,
    Emitter<PlayerState> emit,
  ) async {
    if (removedIndices.isEmpty) return;

    final wasPlaying = state.isPlaying;
    final removedCurrent = removedIndices.contains(state.currentIndex);
    final removedTrack = removedCurrent ? state.currentTrack : null;
    final removedPosition = _lastTransitionPosition;
    final removedListened = _listenedDuration;
    final removedDuration = _effectiveDuration(removedTrack);
    final keptIndices = <int>[
      for (var index = 0; index < state.queue.length; index++)
        if (!removedIndices.contains(index)) index,
    ];
    final nextQueue = [for (final index in keptIndices) state.queue[index]];
    final nextProvenance = [
      for (final index in keptIndices) state.queueProvenance[index],
    ];
    final nextItemIds = [
      for (final index in keptIndices) state.queueItemIds[index],
    ];

    if (removedCurrent) {
      if (removedTrack != null) {
        _reportProgress(
          removedTrack,
          removedPosition,
          duration: removedDuration,
          completed: _isCompletedPosition(removedPosition, removedDuration),
        );
      }
      await _recordCurrentPlay(
        completed: _isCompletedPosition(removedPosition, removedDuration),
      );
    }

    if (nextQueue.isEmpty) {
      _queueEpoch++;
      await _service.clearQueue();
      _resetListening(null);
      _listeningTracker.synchronize(
        trackId: null,
        position: Duration.zero,
        listened: Duration.zero,
        duration: Duration.zero,
        isPlaying: false,
      );
      _lastSessionPosition = Duration.zero;
      emit(
        state.copyWith(
          queue: const [],
          queueProvenance: const [],
          queueItemIds: const [],
          currentIndex: 0,
          currentTrack: null,
          isPlaying: false,
          isLoading: false,
          position: Duration.zero,
          duration: Duration.zero,
          shuffleIndices: null,
          waveSession: null,
          waveContinuationStatus: WaveContinuationStatus.inactive,
        ),
      );
      _scheduleSessionWrite(replaceQueue: true, position: Duration.zero);
      return;
    }

    final currentSlotId = state.currentQueueItemId;
    final removedBeforeCurrent = removedIndices
        .where((index) => index < state.currentIndex)
        .length;

    if (!removedCurrent) {
      final sortedRemoved = removedIndices.toList()..sort();
      final slotIndex = nextItemIds.indexOf(currentSlotId ?? '');
      final normalizedIndex = slotIndex >= 0
          ? slotIndex
          : (state.currentIndex - removedBeforeCurrent).clamp(
              0,
              nextQueue.length - 1,
            );
      final nextTrack = nextQueue[normalizedIndex];

      _queueEpoch++;
      await _service.removeQueueItemsAt(sortedRemoved);

      emit(
        state.copyWith(
          queue: nextQueue,
          queueProvenance: nextProvenance,
          queueItemIds: nextItemIds,
          currentIndex: normalizedIndex,
          currentTrack: nextTrack,
          shuffleIndices: state.isShuffleEnabled
              ? _service.shuffleIndices
              : null,
        ),
      );
      _scheduleSessionWrite(replaceQueue: true);
      if (state.waveSession != null) {
        await _continueWaveIfNeeded(emit);
      }
      return;
    }

    final normalizedIndex = min(
      state.currentIndex - removedBeforeCurrent,
      nextQueue.length - 1,
    ).clamp(0, nextQueue.length - 1);
    final nextTrack = nextQueue[normalizedIndex];

    _queueEpoch++;
    await _service.setQueue(
      nextQueue,
      index: normalizedIndex,
      initialPosition: Duration.zero,
    );
    await _service.setLoopMode(state.loopMode);
    await _service.setShuffleModeEnabled(state.isShuffleEnabled);

    if (removedTrack!.id != nextTrack.id) {
      await _recordListening(
        _listeningTracker.trackChanged(
          previousTrackId: removedTrack.id,
          trackId: nextTrack.id,
          previousPosition: removedPosition,
          previousListened: removedListened,
          previousDuration: removedDuration,
          duration: nextTrack.duration,
          isPlaying: wasPlaying,
          forcedReason: ListeningTransitionReason.unknown,
        ),
      );
    } else {
      await _recordListening(
        _listeningTracker.replayConfirmed(
          trackId: nextTrack.id,
          listened: removedListened,
          duration: nextTrack.duration,
        ),
      );
    }
    _resetListening(nextTrack);
    _lastSessionPosition = Duration.zero;

    emit(
      state.copyWith(
        queue: nextQueue,
        queueProvenance: nextProvenance,
        queueItemIds: nextItemIds,
        currentIndex: normalizedIndex,
        currentTrack: nextTrack,
        isLoading: false,
        position: Duration.zero,
        duration: nextTrack.duration,
        shuffleIndices: state.isShuffleEnabled ? _service.shuffleIndices : null,
      ),
    );
    _scheduleSessionWrite(replaceQueue: true, position: Duration.zero);
    if (wasPlaying) _startPlayback();
    if (state.waveSession != null) {
      await _continueWaveIfNeeded(emit);
    }
  }

  Future<void> _onQueueItemRemoved(
    PlayerQueueItemRemoved e,
    Emitter<PlayerState> emit,
  ) async {
    final index = state.queueItemIds.indexOf(e.queueItemId);
    if (index < 0) return;
    try {
      await _removeQueueEntries({index}, emit);
    } catch (error, stackTrace) {
      await AppLogger.log(
        '[PlayerBloc._onQueueItemRemoved] Error removing ${e.queueItemId}: '
        '$error, stackTrace: $stackTrace',
      );
      emit(
        state.copyWith(
          error: UiError.fromException(
            error,
            stackTrace,
            operation: 'player.remove_queue_item',
          ),
        ),
      );
    }
  }

  /// Moves one slot; its id, provenance and track travel with it.
  Future<void> _onQueueItemMoved(
    PlayerQueueItemMoved e,
    Emitter<PlayerState> emit,
  ) async {
    final length = state.queue.length;
    if (e.from < 0 || e.from >= length || e.to < 0 || e.to >= length) return;
    if (e.from == e.to) return;
    try {
      final service = _service;
      if (service is! ReorderableQueuePort) {
        throw UnsupportedError('This player cannot reorder the queue');
      }
      _queueEpoch++;
      await (service as ReorderableQueuePort).moveQueueItem(e.from, e.to);
      final currentSlotId = state.currentQueueItemId;
      final queue = List<Track>.of(state.queue);
      final provenance = List<QueueEntryProvenance>.of(state.queueProvenance);
      final itemIds = List<String>.of(state.queueItemIds);
      queue.insert(e.to, queue.removeAt(e.from));
      provenance.insert(e.to, provenance.removeAt(e.from));
      itemIds.insert(e.to, itemIds.removeAt(e.from));
      final nextIndex = currentSlotId == null
          ? state.currentIndex
          : itemIds.indexOf(currentSlotId);
      emit(
        state.copyWith(
          queue: queue,
          queueProvenance: provenance,
          queueItemIds: itemIds,
          currentIndex: nextIndex < 0 ? state.currentIndex : nextIndex,
          shuffleIndices: state.isShuffleEnabled
              ? _service.shuffleIndices
              : null,
        ),
      );
      _scheduleSessionWrite(replaceQueue: true);
    } catch (error, stackTrace) {
      await AppLogger.log(
        '[PlayerBloc._onQueueItemMoved] Error: $error, stackTrace: $stackTrace',
      );
      emit(
        state.copyWith(
          error: UiError.fromException(
            error,
            stackTrace,
            operation: 'player.move_queue_item',
          ),
        ),
      );
    }
  }

  /// Adds tracks after the current queue as new slots, even when a track is
  /// already queued.
  Future<void> _onTracksAppended(
    PlayerTracksAppended e,
    Emitter<PlayerState> emit,
  ) async {
    if (e.tracks.isEmpty) return;
    if (state.queue.isEmpty || state.currentTrack == null) {
      await _onQueueSet(PlayerQueueSet(e.tracks, autoPlay: false), emit);
      return;
    }
    try {
      await _service.appendQueue(e.tracks);
      emit(
        state.copyWith(
          queue: [...state.queue, ...e.tracks],
          queueProvenance: [
            ...state.queueProvenance,
            ...List.filled(
              e.tracks.length,
              const QueueEntryProvenance.manual(),
            ),
          ],
          queueItemIds: [
            ...state.queueItemIds,
            for (final _ in e.tracks) _newQueueItemId(),
          ],
          shuffleIndices: state.isShuffleEnabled
              ? _service.shuffleIndices
              : null,
        ),
      );
      _scheduleSessionWrite(replaceQueue: true);
    } catch (error, stackTrace) {
      await AppLogger.log(
        '[PlayerBloc._onTracksAppended] Error: $error, stackTrace: $stackTrace',
      );
      emit(
        state.copyWith(
          error: UiError.fromException(
            error,
            stackTrace,
            operation: 'player.append_tracks',
          ),
        ),
      );
    }
  }

  /// Atomically inserts [e.tracks] right after [state.currentIndex] (or starts
  /// them as a new queue if the queue is empty).
  Future<void> _onTracksQueuedNext(
    PlayerTracksQueuedNext e,
    Emitter<PlayerState> emit,
  ) async {
    if (e.tracks.isEmpty) return;
    if (state.queue.isEmpty || state.currentTrack == null) {
      await _onQueueSet(PlayerQueueSet(e.tracks, autoPlay: true), emit);
      return;
    }
    try {
      final insertAt = (state.currentIndex + 1).clamp(0, state.queue.length);
      final firstAppended = state.queue.length;
      final newIds = [for (final _ in e.tracks) _newQueueItemId()];
      final newProvenance = List.filled(
        e.tracks.length,
        const QueueEntryProvenance.manual(),
      );
      final nextQueue = [
        ...state.queue.sublist(0, insertAt),
        ...e.tracks,
        ...state.queue.sublist(insertAt),
      ];
      final nextProvenance = [
        ...state.queueProvenance.sublist(0, insertAt),
        ...newProvenance,
        ...state.queueProvenance.sublist(insertAt),
      ];
      final nextItemIds = [
        ...state.queueItemIds.sublist(0, insertAt),
        ...newIds,
        ...state.queueItemIds.sublist(insertAt),
      ];

      if (insertAt == firstAppended) {
        await _service.appendQueue(e.tracks);
      } else if (_service is ReorderableQueuePort) {
        await _service.appendQueue(e.tracks);
        _queueEpoch++;
        final reorderable = _service as ReorderableQueuePort;
        for (var i = 0; i < e.tracks.length; i++) {
          await reorderable.moveQueueItem(firstAppended + i, insertAt + i);
        }
      } else {
        final wasPlaying = state.isPlaying;
        _queueEpoch++;
        await _service.setQueue(
          nextQueue,
          index: state.currentIndex,
          initialPosition: state.position,
        );
        await _service.setLoopMode(state.loopMode);
        await _service.setShuffleModeEnabled(state.isShuffleEnabled);
        if (wasPlaying) _startPlayback();
      }

      emit(
        state.copyWith(
          queue: nextQueue,
          queueProvenance: nextProvenance,
          queueItemIds: nextItemIds,
          shuffleIndices: state.isShuffleEnabled
              ? _service.shuffleIndices
              : null,
        ),
      );
      _scheduleSessionWrite(replaceQueue: true);
    } catch (error, stackTrace) {
      await AppLogger.log(
        '[PlayerBloc._onTracksQueuedNext] Error: '
        '$error, stackTrace: $stackTrace',
      );
      emit(
        state.copyWith(
          error: UiError.fromException(
            error,
            stackTrace,
            operation: 'player.queue_tracks_next',
          ),
        ),
      );
    }
  }

  void _completeTrackRemoval(
    PlayerTrackRemoved event, {
    Object? error,
    StackTrace? stackTrace,
  }) {
    final completer = event.completer;
    if (completer == null || completer.isCompleted) return;
    if (error == null) {
      completer.complete();
    } else {
      completer.completeError(error, stackTrace);
    }
  }

  Future<void> _onPlayPause(
    PlayerPlayPauseToggled e,
    Emitter<PlayerState> emit,
  ) async {
    try {
      if (state.isPlaying) {
        await _service.pause();
      } else {
        _startPlayback();
      }
    } catch (e, st) {
      AppLogger.log('[PlayerBloc._onPlayPause] Error: $e, stackTrace: $st');
      emit(
        state.copyWith(
          error: UiError.fromException(
            e,
            st,
            operation: 'player.toggle_playback',
          ),
        ),
      );
    }
  }

  Future<void> _onSeeked(PlayerSeeked e, Emitter<PlayerState> emit) async {
    try {
      await _seekTo(e.position, emit);
    } catch (e, st) {
      AppLogger.log('[PlayerBloc._onSeeked] Error: $e, stackTrace: $st');
      emit(
        state.copyWith(
          error: UiError.fromException(e, st, operation: 'player.seek'),
        ),
      );
    }
  }

  /// Сброс [_lastObservedPosition] обязателен: иначе следующий тик позиции
  /// посчитает перемотку вперёд прослушанным временем и раздует статистику.
  Future<void> _seekTo(
    Duration position,
    Emitter<PlayerState> emit, {
    bool recordListeningEvent = true,
  }) async {
    final track = state.currentTrack;
    final from = state.position;
    final listened = _listenedDuration;
    _lastObservedPosition = null;
    await _service.seek(position);
    _lastTransitionPosition = position;
    if (recordListeningEvent && track != null) {
      await _recordListening(
        _listeningTracker.seekConfirmed(
          trackId: track.id,
          from: from,
          to: position,
          listened: listened,
          duration: _effectiveDuration(track),
        ),
      );
    }
    _lastSessionPosition = position;
    emit(state.copyWith(position: position));
    _scheduleSessionWrite(position: position);
  }

  Future<void> _onTrackSelected(
    PlayerTrackSelected e,
    Emitter<PlayerState> emit,
  ) async {
    try {
      if (e.index < 0 || e.index >= state.queue.length) return;
      final selectedTrack = state.queue[e.index];
      final selectedSlotId = e.index < state.queueItemIds.length
          ? state.queueItemIds[e.index]
          : null;
      final isSameSlot =
          selectedSlotId != null && state.currentQueueItemId != null
          ? state.currentQueueItemId == selectedSlotId
          : state.currentIndex == e.index;
      if (isSameSlot) {
        final listened = _listenedDuration;
        emit(state.copyWith(position: Duration.zero, isLoading: true));
        await _service.seekToIndex(e.index);
        _startPlayback();
        _lastObservedPosition = null;
        _lastTransitionPosition = Duration.zero;
        _scheduleSessionWrite(position: Duration.zero);
        await _recordListening(
          _listeningTracker.replayConfirmed(
            trackId: selectedTrack.id,
            listened: listened,
            duration: _effectiveDuration(selectedTrack),
            reason: ListeningTransitionReason.queueSelection,
          ),
        );
        return;
      }
      _beginPlaybackTimer(selectedTrack);
      emit(
        state.copyWith(
          currentIndex: e.index,
          currentTrack: selectedTrack,
          position: Duration.zero,
          duration: selectedTrack.duration,
          isLoading: true,
        ),
      );
      _listeningTracker.navigationRequested(
        ListeningNavigationIntent.queueSelection,
      );
      _waveNextTransitionSkipped = true;
      await _service.seekToIndex(e.index);
      _startPlayback();
    } catch (e, st) {
      _waveNextTransitionSkipped = false;
      _listeningTracker.cancelNavigationRequest();
      AppLogger.log('[PlayerBloc._onTrackSelected] Error: $e, stackTrace: $st');
      emit(
        state.copyWith(
          error: UiError.fromException(e, st, operation: 'player.select_track'),
        ),
      );
    }
  }

  Future<void> _onSkip(
    SkipDirection direction,
    Emitter<PlayerState> emit,
  ) async {
    if (state.currentTrack == null) return;
    try {
      final action = _skipTrack(
        direction,
        position: state.position,
        hasNext: state.hasNext,
        hasPrev: state.hasPrev,
      );
      switch (action) {
        case RestartCurrentTrack():
          final track = state.currentTrack!;
          final listened = _listenedDuration;
          await _seekTo(Duration.zero, emit, recordListeningEvent: false);
          await _recordListening(
            _listeningTracker.replayConfirmed(
              trackId: track.id,
              listened: listened,
              duration: _effectiveDuration(track),
              reason: ListeningTransitionReason.userPrevious,
            ),
          );
        case AdvanceToNextTrack():
          _listeningTracker.navigationRequested(
            ListeningNavigationIntent.userNext,
          );
          _waveNextTransitionSkipped = true;
          await _service.skipToNext();
        case AdvanceToPreviousTrack():
          _listeningTracker.navigationRequested(
            ListeningNavigationIntent.userPrevious,
          );
          _waveNextTransitionSkipped = true;
          await _service.skipToPrevious();
        case SkipRejected():
          break;
      }
    } catch (e, st) {
      _waveNextTransitionSkipped = false;
      _listeningTracker.cancelNavigationRequest();
      AppLogger.log('[PlayerBloc._onSkip] Error: $e, stackTrace: $st');
      emit(
        state.copyWith(
          error: UiError.fromException(e, st, operation: 'player.skip'),
        ),
      );
    }
  }

  Future<void> _onShuffleToggle(
    PlayerShuffleToggled e,
    Emitter<PlayerState> emit,
  ) async {
    try {
      final next = !state.isShuffleEnabled;
      await _service.setShuffleModeEnabled(next);
      emit(
        state.copyWith(
          isShuffleEnabled: next,
          shuffleIndices: next ? _service.shuffleIndices : null,
        ),
      );
      _scheduleSessionWrite();
    } catch (e, st) {
      AppLogger.log('[PlayerBloc._onShuffleToggle] Error: $e, stackTrace: $st');
      emit(
        state.copyWith(
          error: UiError.fromException(
            e,
            st,
            operation: 'player.toggle_shuffle',
          ),
        ),
      );
    }
  }

  Future<void> _onRepeatCycle(
    PlayerRepeatCycled e,
    Emitter<PlayerState> emit,
  ) async {
    try {
      final next = state.loopMode == PlaybackLoopMode.off
          ? PlaybackLoopMode.all
          : state.loopMode == PlaybackLoopMode.all
          ? PlaybackLoopMode.one
          : PlaybackLoopMode.off;
      await _service.setLoopMode(next);
      emit(state.copyWith(loopMode: next));
      _scheduleSessionWrite();
    } catch (e, st) {
      AppLogger.log('[PlayerBloc._onRepeatCycle] Error: $e, stackTrace: $st');
      emit(
        state.copyWith(
          error: UiError.fromException(e, st, operation: 'player.cycle_repeat'),
        ),
      );
    }
  }

  void _onPosition(_PlayerPositionUpdated e, Emitter<PlayerState> emit) {
    if (e.epoch != null && e.epoch != _queueEpoch) return;
    final track = state.currentTrack;
    if (track == null) {
      _resetListening(null);
    } else {
      if (_listeningTrackId != track.id) _resetListening(track);
      final previous = _lastObservedPosition;
      if (state.isPlaying && previous != null) {
        final delta = e.position - previous;
        if (delta > Duration.zero) {
          _listenedDuration += delta;
          if (_listenedDuration - _lastCheckpointedDuration >=
              const Duration(seconds: 5)) {
            _lastCheckpointedDuration = _listenedDuration;
            _scheduleCheckpoint(track, _listenedDuration);
          }
        }
      }
      _lastObservedPosition = e.position;
      if (previous == null || e.position >= previous) {
        _lastTransitionPosition = e.position;
      }
    }
    if (track != null) {
      _listeningTracker.positionUpdated(
        trackId: track.id,
        position: e.position,
        listened: _listenedDuration,
        duration: _effectiveDuration(track),
      );
    }
    emit(state.copyWith(position: e.position));
    if (!state.isRestoring &&
        (e.position - _lastSessionPosition).abs() >=
            const Duration(seconds: 5)) {
      _lastSessionPosition = e.position;
      _scheduleSessionWrite(position: e.position);
      if (track != null && state.isPlaying) {
        _reportProgress(
          track,
          e.position,
          duration: _effectiveDuration(track),
          completed: false,
        );
      }
    }
  }

  void _onDuration(_PlayerDurationUpdated e, Emitter<PlayerState> emit) {
    if (e.epoch != null && e.epoch != _queueEpoch) return;
    final track = state.currentTrack;
    if (track != null) {
      _listeningTracker.positionUpdated(
        trackId: track.id,
        position: state.position,
        listened: _listenedDuration,
        duration: e.duration,
      );
    }
    emit(state.copyWith(duration: e.duration));
  }

  Future<void> _onPlaying(
    _PlayerPlayingUpdated e,
    Emitter<PlayerState> emit,
  ) async {
    if (e.playing != state.isPlaying) _lastObservedPosition = null;
    await _recordListening(
      _listeningTracker.playingChanged(
        trackId: state.currentTrack?.id,
        isPlaying: e.playing,
        position: state.position,
        listened: _listenedDuration,
        duration: _effectiveDuration(state.currentTrack),
      ),
    );
    if (e.playing && !state.isPlaying && state.currentTrack != null) {
      unawaited(_analytics.logEvent('first_playback_started'));
    }
    final wasPlaying = state.isPlaying;
    emit(state.copyWith(isPlaying: e.playing));
    if (!e.playing && state.currentTrack != null) {
      _scheduleSessionWrite();
      if (wasPlaying) {
        _reportProgress(
          state.currentTrack!,
          state.position,
          duration: _effectiveDuration(state.currentTrack),
          completed: false,
        );
      }
    }
  }

  Future<void> _onIndex(
    _PlayerIndexUpdated e,
    Emitter<PlayerState> emit,
  ) async {
    if (e.epoch != null && e.epoch != _queueEpoch) return;
    if (e.index >= 0 && e.index < state.queue.length) {
      final nextTrack = state.queue[e.index];
      final nextSlotId = e.index < state.queueItemIds.length
          ? state.queueItemIds[e.index]
          : null;
      final isSlotTransition =
          state.currentQueueItemId != null && nextSlotId != null
          ? state.currentQueueItemId != nextSlotId
          : state.currentIndex != e.index;
      if (!isSlotTransition) {
        if (state.currentIndex != e.index || state.currentTrack != nextTrack) {
          emit(state.copyWith(currentIndex: e.index, currentTrack: nextTrack));
        }
        return;
      }

      final previousTrack = state.currentTrack;
      final previousPosition = _lastTransitionPosition;
      final previousListened = _listenedDuration;
      final previousDuration = _effectiveDuration(previousTrack);
      final completedPrevious = _isCompletedPosition(
        previousPosition,
        previousDuration,
      );

      if (previousTrack != null) {
        _reportProgress(
          previousTrack,
          previousPosition,
          duration: previousDuration,
          completed: completedPrevious,
        );
        if (previousTrack.id != nextTrack.id) {
          await _recordListening(
            _listeningTracker.trackChanged(
              previousTrackId: previousTrack.id,
              trackId: nextTrack.id,
              previousPosition: previousPosition,
              previousListened: previousListened,
              previousDuration: previousDuration,
              duration: nextTrack.duration,
              isPlaying: state.isPlaying,
            ),
          );
        } else {
          await _recordListening(
            _listeningTracker.replayConfirmed(
              trackId: nextTrack.id,
              listened: previousListened,
              duration: nextTrack.duration,
            ),
          );
        }
      }
      await _recordCurrentPlay(completed: completedPrevious);
      _resetListening(nextTrack);

      var waveSession = state.waveSession;
      if (waveSession != null && previousTrack != null) {
        waveSession = waveSession.recordPlayed(
          previousTrack.id,
          skipped: _waveNextTransitionSkipped,
          contextSize: _waveOrchestrator.recentContextSize,
          cooldownSize: _waveOrchestrator.recentCooldownSize,
        );
      }
      _waveNextTransitionSkipped = false;
      emit(
        state.copyWith(
          currentIndex: e.index,
          currentTrack: nextTrack,
          position: Duration.zero,
          duration: nextTrack.duration,
          waveSession: waveSession,
        ),
      );
      _lastSessionPosition = Duration.zero;
      _scheduleSessionWrite(position: Duration.zero);
      await _continueWaveIfNeeded(emit);
    }
  }

  Future<void> _onProcessing(
    _PlayerProcessingUpdated e,
    Emitter<PlayerState> emit,
  ) async {
    if (e.epoch != null && e.epoch != _queueEpoch) return;
    final loading =
        e.state == PlaybackProcessingState.loading ||
        e.state == PlaybackProcessingState.buffering;
    emit(state.copyWith(isLoading: loading));
    if (e.state == PlaybackProcessingState.ready) {
      _finishPlaybackTimer();
    }
    if (e.state == PlaybackProcessingState.completed) {
      final track = state.currentTrack;
      if (track != null) {
        final effectiveDur = _effectiveDuration(track);
        await _recordListening(
          _listeningTracker.processingCompleted(
            trackId: track.id,
            position: _lastTransitionPosition,
            listened: _listenedDuration,
            duration: effectiveDur,
          ),
        );
        _reportProgress(
          track,
          effectiveDur > Duration.zero ? effectiveDur : _lastTransitionPosition,
          duration: effectiveDur,
          completed: true,
        );
      }
      await _recordCurrentPlay(completed: true);
      _lastSessionPosition = Duration.zero;
      _scheduleSessionWrite(position: Duration.zero);
    }
  }

  void _beginPlaybackTimer(Track track) {
    _playbackStartWatch = Stopwatch()..start();
    if (track.isSharedPlayable) {
      _playbackStartSource = 'shared';
    } else if (track.isCloudTrack) {
      _playbackStartSource = 'cloud';
    } else if (track.filePath != null && track.filePath!.isNotEmpty) {
      _playbackStartSource = 'local';
    } else {
      _playbackStartSource = switch (track.source.type) {
        SourceType.soundcloud => 'soundcloud',
        SourceType.youtube => 'youtube',
        SourceType.spotify => 'spotify',
        _ => 'other',
      };
    }
  }

  void _finishPlaybackTimer() {
    final watch = _playbackStartWatch;
    if (watch == null) return;
    watch.stop();
    final elapsedMs = watch.elapsedMilliseconds;
    final source = _playbackStartSource ?? 'other';
    _playbackStartWatch = null;
    _playbackStartSource = null;
    AppLogger.event(
      'playback.ready',
      message: 'Playback ready ($source) in ${elapsedMs}ms',
      durationMs: elapsedMs,
      fields: {'source_category': source},
    );
    unawaited(
      _analytics.logEvent(
        'playback_started',
        properties: {
          'source_category': source,
          'duration_ms': elapsedMs,
        },
      ),
    );
  }

  void _startPlayback() {
    unawaited(
      _service.play().catchError((Object error, StackTrace stackTrace) {
        _playbackStartWatch = null;
        unawaited(
          AppLogger.captureException(
            error,
            stackTrace,
            operation: 'playback.start_failed',
            message: '[PlayerBloc] Error starting playback: $error',
          ),
        );
        unawaited(
          _analytics.logEvent(
            'playback_failed',
            properties: {
              'source_category': _playbackStartSource ?? 'other',
              'error_category': 'unknown',
            },
          ),
        );
        if (!isClosed) add(_PlayerPlaybackFailed(error, stackTrace));
      }),
    );
  }

  void _resetListening(Track? track) {
    _listeningTrackId = track?.id;
    _listenedDuration = Duration.zero;
    _lastObservedPosition = null;
    _lastCheckpointedDuration = Duration.zero;
    _lastTransitionPosition = Duration.zero;
  }

  Duration _effectiveDuration(Track? track) {
    if (track == null) return Duration.zero;
    if (state.currentTrack?.id == track.id && state.duration > Duration.zero) {
      return state.duration;
    }
    return track.duration;
  }

  static bool _isCompletedPosition(Duration position, Duration duration) {
    if (position <= Duration.zero || duration <= Duration.zero) return false;
    final toleranceMs = (duration.inMilliseconds ~/ 100).clamp(2000, 5000);
    return (duration.inMilliseconds - position.inMilliseconds) <= toleranceMs;
  }

  void _reportProgress(
    Track track,
    Duration position, {
    required Duration duration,
    required bool completed,
  }) {
    final callback = _onReportProgress;
    if (callback == null) return;
    try {
      callback(
        track,
        position,
        duration > Duration.zero ? duration : null,
        completed: completed,
      );
    } catch (error, stackTrace) {
      unawaited(
        AppLogger.log(
          '[PlayerBloc] Error reporting progress: '
          '$error, stackTrace: $stackTrace',
        ),
      );
    }
  }

  Future<void> _recordListening(Future<void> write) async {
    try {
      await write;
    } catch (error, stackTrace) {
      await AppLogger.log(
        '[PlayerBloc] Error saving listening event: '
        '$error, stackTrace: $stackTrace',
      );
    }
  }

  void _scheduleCheckpoint(Track track, Duration listened) {
    // Provider items played from shared streams have no library row.
    if (track.isSharedPlayable) return;
    _checkpointWrites = _checkpointWrites
        .then((_) async {
          await _checkpoints.save(track, listened);
        })
        .catchError((Object error, StackTrace stackTrace) async {
          await AppLogger.log(
            '[PlayerBloc] Error saving listening checkpoint: '
            '$error, stackTrace: $stackTrace',
          );
        });
  }

  Future<void> _recordCurrentPlay({bool completed = false}) async {
    final track = state.currentTrack;
    final listened = _listenedDuration;
    _listenedDuration = Duration.zero;
    _lastObservedPosition = null;
    if (track == null || listened <= Duration.zero) return;
    if (track.isSharedPlayable) {
      if (completed || listened >= const Duration(seconds: 10)) {
        try {
          _onExternalPlayCompleted?.call(track, listened);
        } catch (error, stackTrace) {
          await AppLogger.log(
            '[PlayerBloc] Error reporting external play: '
            '$error, stackTrace: $stackTrace',
          );
        }
      }
      return;
    }
    try {
      await _checkpointWrites;
      final checkpoint = await _checkpoints.save(track, listened);
      await _saveListeningSummary(track, listened, summaryId: checkpoint.id);
      await _checkpoints.clear(checkpoint.id);
    } catch (error, stackTrace) {
      await AppLogger.log(
        '[PlayerBloc] Error recording play: $error, stackTrace: $stackTrace',
      );
    }
  }

  void _scheduleSessionWrite({bool replaceQueue = false, Duration? position}) {
    final snapshot = _sessionSnapshot(position: position);
    _sessionWrites = _sessionWrites
        .then((_) async {
          if (snapshot.queueTrackIds.isEmpty) {
            await _sessions.clear();
          } else if (replaceQueue) {
            await _sessions.replace(snapshot);
          } else {
            await _sessions.updatePlayback(snapshot);
          }
        })
        .catchError((Object error, StackTrace stackTrace) async {
          await AppLogger.log(
            '[PlayerBloc] Error saving playback session: '
            '$error, stackTrace: $stackTrace',
          );
        });
  }

  PlaybackSession _sessionSnapshot({Duration? position}) {
    // Every slot is saved, so a track queued twice stays queued twice.
    final lastSlot = state.queue.isEmpty ? 0 : state.queue.length - 1;
    return PlaybackSession(
      queueTrackIds: [for (final track in state.queue) track.id],
      queueItemIds: List.of(state.queueItemIds),
      currentTrackId: state.currentTrack?.id,
      currentQueueItemId: state.currentQueueItemId,
      queueProvenance: List.of(state.queueProvenance),
      waveSession: state.waveSession,
      waveScopeGeneration: _waveGeneration,
      waveOwner: _waveOwner,
      currentQueuePosition: state.currentIndex.clamp(0, lastSlot),
      position: position ?? state.position,
      shuffleEnabled: state.isShuffleEnabled,
      loopMode: state.loopMode,
      updatedAt: DateTime.now(),
    );
  }

  Future<void> _flushSession() async {
    if (!state.isRestoring) _scheduleSessionWrite();
    await _sessionWrites;
    await _checkpointWrites;
  }

  @override
  Future<void> close() async {
    if (_accountListener != null) {
      _accountScope?.removeListener(_accountListener!);
    }
    if (_waveMixModeListener != null) {
      _waveMixModeListenable?.removeListener(_waveMixModeListener!);
    }
    await _signedInSub?.cancel();
    await _rekeyedSub?.cancel();
    await _deletedTracksSub?.cancel();
    await _scopeSub?.cancel();
    await _commandSub?.cancel();
    await _positionSub?.cancel();
    await _durationSub?.cancel();
    await _playingSub?.cancel();
    await _indexSub?.cancel();
    await _processingSub?.cancel();
    await _recordCurrentPlay();
    await _flushSession();
    await super.close();
  }
}

EventTransformer<E> _sequential<E>() =>
    (events, mapper) => events.asyncExpand(mapper);
