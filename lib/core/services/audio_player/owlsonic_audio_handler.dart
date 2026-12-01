import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:owlsonic/core/services/playback/playback_snapshot.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';
import 'package:owlsonic/layers/domain/repositories/playback_command_bus.dart';

/// Адаптер между системной media session и приложением.
///
/// Команды (экран блокировки, наушники, Bluetooth) не трогают плеер напрямую —
/// они уходят в [PlaybackCommandBus], где решение принимает PlayerBloc через
/// SkipTrackUseCase. В обратную сторону handler только зеркалит состояние
/// воспроизведения в нотификацию; он читает его из [PlaybackStateSource] и не
/// знает, какой движок за ним стоит.
class OwlsonicAudioHandler extends BaseAudioHandler with SeekHandler {
  OwlsonicAudioHandler({
    required PlaybackStateSource playback,
    required PlaybackCommandBus commands,
  }) : _playback = playback,
       _commands = commands {
    _subscribe();
  }

  final PlaybackStateSource _playback;
  final PlaybackCommandBus _commands;
  StreamSubscription<PlaybackSnapshot>? _subscription;
  List<String> _queueIds = const [];
  Duration? _lastDuration;

  // Входящие команды: только формулируем намерение, решение принимает блок.

  @override
  Future<void> play() async => _commands.send(const PlayRequested());

  @override
  Future<void> pause() async => _commands.send(const PauseRequested());

  @override
  Future<void> stop() async => _commands.send(const StopRequested());

  @override
  Future<void> skipToNext() async => _commands.send(const SkipNextRequested());

  @override
  Future<void> skipToPrevious() async =>
      _commands.send(const SkipPreviousRequested());

  /// Покрывает и fastForward/rewind: [SeekHandler] выражает их через seek.
  @override
  Future<void> seek(Duration position) async =>
      _commands.send(SeekRequested(position));

  @override
  Future<void> skipToQueueItem(int index) async =>
      _commands.send(QueueItemRequested(index));

  // Исходящее состояние: плеер → media session.

  void _subscribe() {
    _subscription = _playback.snapshots.listen(
      _onSnapshot,
      onError: (Object e, StackTrace st) => AppLogger.log(
        '[OwlsonicAudioHandler] playback state error: $e, stackTrace: $st',
      ),
    );
    // Потоки не воспроизводят последнее значение: начальное состояние читаем
    // сами, после подписки, чтобы между ними ничего не потерялось.
    _onSnapshot(_playback.snapshot);
  }

  void _onSnapshot(PlaybackSnapshot snapshot) {
    final ids = snapshot.queue.map((entry) => entry.id).toList();
    if (!_sameIds(_queueIds, ids)) {
      _queueIds = ids;
      queue.add(snapshot.queue.map(_toMediaItem).toList());
    }
    final current = snapshot.current;
    if (current == null) {
      if (mediaItem.value != null) {
        mediaItem.add(null);
      }
      _lastDuration = null;
    } else if (mediaItem.value?.id != current.id) {
      final item = _toMediaItem(current);
      final dur = snapshot.duration;
      _lastDuration = dur;
      mediaItem.add(
        dur != null && dur > Duration.zero && item.duration != dur
            ? item.copyWith(duration: dur)
            : item,
      );
    } else if (snapshot.duration != _lastDuration) {
      // Длительность из Track может расходиться с реальной — иначе скраббер на
      // экране блокировки врёт.
      _lastDuration = snapshot.duration;
      _onDuration(snapshot.duration);
    }
    _broadcastState(snapshot);
  }

  void _onDuration(Duration? duration) {
    final current = mediaItem.value;
    if (current == null || duration == null || duration <= Duration.zero)
      return;
    if (current.duration == duration) return;
    mediaItem.add(current.copyWith(duration: duration));
  }

  void _broadcastState(PlaybackSnapshot state) {
    final actions = state.actions;
    final controls = [
      // skipToPrevious всегда доступна: на первом треке она перематывает
      // трек в начало, поэтому скрывать её нельзя.
      if (actions.contains(PlaybackAction.skipToPrevious))
        MediaControl.skipToPrevious,
      if (actions.contains(PlaybackAction.playPause))
        if (state.playing) MediaControl.pause else MediaControl.play,
      if (actions.contains(PlaybackAction.skipToNext)) MediaControl.skipToNext,
    ];
    playbackState.add(
      playbackState.value.copyWith(
        controls: controls,
        systemActions: {
          if (actions.contains(PlaybackAction.seek)) ...const {
            MediaAction.seek,
            MediaAction.seekForward,
            MediaAction.seekBackward,
          },
        },
        androidCompactActionIndices: List.generate(
          controls.length < 3 ? controls.length : 3,
          (index) => index,
        ),
        processingState: switch (state.processing) {
          PlaybackProcessingState.idle => AudioProcessingState.idle,
          PlaybackProcessingState.loading => AudioProcessingState.loading,
          PlaybackProcessingState.buffering => AudioProcessingState.buffering,
          PlaybackProcessingState.ready => AudioProcessingState.ready,
          PlaybackProcessingState.completed => AudioProcessingState.completed,
        },
        playing: state.playing,
        updatePosition: state.position,
        bufferedPosition: state.bufferedPosition,
        speed: state.speed,
        queueIndex: state.index,
        repeatMode: switch (state.loopMode) {
          PlaybackLoopMode.off => AudioServiceRepeatMode.none,
          PlaybackLoopMode.all => AudioServiceRepeatMode.all,
          PlaybackLoopMode.one => AudioServiceRepeatMode.one,
        },
        shuffleMode: state.shuffleEnabled
            ? AudioServiceShuffleMode.all
            : AudioServiceShuffleMode.none,
      ),
    );
  }

  static MediaItem _toMediaItem(PlaybackQueueEntry entry) => MediaItem(
    id: entry.id,
    title: entry.title,
    artist: entry.artist,
    album: entry.album,
    artUri: entry.artUri,
    duration: entry.duration,
  );

  /// Отписывается только от состояния; контроллер, адаптер и плеер остаются
  /// у владельца.
  Future<void> dispose() async {
    await _subscription?.cancel();
    _subscription = null;
  }

  static bool _sameIds(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
