import 'package:just_audio/just_audio.dart';
import 'package:owlsonic/core/infrastructure/mappers/track_audio_mapper.dart';
import 'package:owlsonic/core/services/cloud/cloud_playback_source.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';

void log(String message) {
  AppLogger.warning(message, operation: 'audio_player.command');
}

class AudioPlayerService implements AudioPlayerPort, ReorderableQueuePort {
  AudioPlayerService({required this.appDir, this.cloudPlayback});

  final String appDir;

  /// Resolves OwlSonic cloud tracks (local file first, then signed URL).
  final CloudPlaybackSourceSelector? cloudPlayback;
  final AudioPlayer _player = AudioPlayer();

  /// Только для инфраструктуры: [OwlsonicAudioHandler] зеркалит состояние
  /// плеера в системную media session и читает то, что домену не нужно
  /// (буфер, скорость, теги источников). Не часть [AudioPlayerPort].
  AudioPlayer get rawPlayer => _player;

  @override
  Stream<Duration> get positionStream => _player.positionStream;
  @override
  Stream<Duration?> get durationStream => _player.durationStream;
  @override
  Stream<bool> get playingStream => _player.playingStream;
  @override
  Stream<int?> get indexStream => _player.currentIndexStream;
  @override
  Stream<PlaybackProcessingState> get processingStream =>
      _player.processingStateStream.map(_mapProcessingState);
  @override
  List<int>? get shuffleIndices => _player.shuffleIndices;

  @override
  Future<void> play() async {
    try {
      await _player.play();
    } catch (e, st) {
      log('[AudioPlayerService.play] Error playing: $e, stackTrace: $st');
      rethrow;
    }
  }

  @override
  Future<void> pause() async {
    try {
      await _player.pause();
    } catch (e, st) {
      log('[AudioPlayerService.pause] Error pausing: $e, stackTrace: $st');
      rethrow;
    }
  }

  @override
  Future<void> seek(Duration position) async {
    try {
      await _player.seek(position);
    } catch (e, st) {
      log(
        '[AudioPlayerService.seek] Error seeking to $position: $e, stackTrace: $st',
      );
      rethrow;
    }
  }

  @override
  Future<void> seekToIndex(int index) async {
    try {
      await _player.seek(Duration.zero, index: index);
    } catch (e, st) {
      log(
        '[AudioPlayerService.seekToIndex] Error seeking to index $index: $e, stackTrace: $st',
      );
      rethrow;
    }
  }

  @override
  Future<void> skipToNext() async {
    try {
      await _player.seekToNext();
    } catch (e, st) {
      log(
        '[AudioPlayerService.skipToNext] Error skipping to next: $e, stackTrace: $st',
      );
      rethrow;
    }
  }

  @override
  Future<void> skipToPrevious() async {
    try {
      await _player.seekToPrevious();
    } catch (e, st) {
      log(
        '[AudioPlayerService.skipToPrevious] Error skipping to previous: $e, stackTrace: $st',
      );
      rethrow;
    }
  }

  @override
  Future<void> setVolume(double volume) =>
      _player.setVolume(volume.clamp(0.0, 1.0));

  @override
  Future<void> setLoopMode(PlaybackLoopMode mode) async {
    try {
      await _player.setLoopMode(switch (mode) {
        PlaybackLoopMode.off => LoopMode.off,
        PlaybackLoopMode.all => LoopMode.all,
        PlaybackLoopMode.one => LoopMode.one,
      });
    } catch (e, st) {
      log(
        '[AudioPlayerService.setLoopMode] Error setting loop mode to $mode: $e, stackTrace: $st',
      );
      rethrow;
    }
  }

  @override
  Future<void> setShuffleModeEnabled(bool enabled) async {
    try {
      await _player.setShuffleModeEnabled(enabled);
    } catch (e, st) {
      log(
        '[AudioPlayerService.setShuffleModeEnabled] Error: $e, stackTrace: $st',
      );
      rethrow;
    }
  }

  @override
  Future<void> setQueue(
    List<Track> tracks, {
    int index = 0,
    Duration initialPosition = Duration.zero,
  }) async {
    try {
      await _player.stop();
      final sources = tracks
          .map((t) => t.toAudioSource(appDir, cloud: cloudPlayback))
          .toList();

      await _player.setAudioSources(
        sources,
        initialIndex: index,
        initialPosition: initialPosition,
      );
    } catch (e, st) {
      log(
        '[AudioPlayerService.setQueue] Error setting queue: $e, stackTrace: $st',
      );
      rethrow;
    }
  }

  @override
  Future<void> appendQueue(List<Track> tracks) async {
    if (tracks.isEmpty) return;
    try {
      await _player.addAudioSources(
        tracks
            .map((track) => track.toAudioSource(appDir, cloud: cloudPlayback))
            .toList(),
      );
    } catch (e, st) {
      log(
        '[AudioPlayerService.appendQueue] Error appending queue: '
        '$e, stackTrace: $st',
      );
      rethrow;
    }
  }

  /// Seam for [JustAudioAdapter]: same as [setQueue] for sources that were
  /// already built from resolved tracks.
  Future<void> setSources(
    List<AudioSource> sources, {
    int index = 0,
    Duration initialPosition = Duration.zero,
  }) async {
    try {
      await _player.stop();
      await _player.setAudioSources(
        sources,
        initialIndex: index,
        initialPosition: initialPosition,
      );
    } catch (e, st) {
      log(
        '[AudioPlayerService.setQueue] Error setting queue: $e, stackTrace: $st',
      );
      rethrow;
    }
  }

  /// Seam for [JustAudioAdapter]: same as [appendQueue] for built sources.
  Future<void> appendSources(List<AudioSource> sources) async {
    if (sources.isEmpty) return;
    try {
      await _player.addAudioSources(sources);
    } catch (e, st) {
      log(
        '[AudioPlayerService.appendQueue] Error appending queue: '
        '$e, stackTrace: $st',
      );
      rethrow;
    }
  }

  @override
  Future<void> removeQueueItemsAt(List<int> indices) async {
    if (indices.isEmpty) return;
    final descending = indices.toSet().toList()
      ..sort((left, right) => right.compareTo(left));
    try {
      for (final index in descending) {
        if (index < 0 || index >= _player.audioSources.length) continue;
        await _player.removeAudioSourceAt(index);
      }
    } catch (e, st) {
      log(
        '[AudioPlayerService.removeQueueItemsAt] Error removing queue items: '
        '$e, stackTrace: $st',
      );
      rethrow;
    }
  }

  @override
  Future<void> moveQueueItem(int from, int to) async {
    try {
      await _player.moveAudioSource(from, to);
    } catch (e, st) {
      log(
        '[AudioPlayerService.moveQueueItem] Error moving $from to $to: '
        '$e, stackTrace: $st',
      );
      rethrow;
    }
  }

  @override
  Future<void> clearQueue() async {
    try {
      await _player.pause();
      await _player.clearAudioSources();
    } catch (e, st) {
      log(
        '[AudioPlayerService.clearQueue] Error clearing queue: $e, stackTrace: $st',
      );
      rethrow;
    }
  }

  @override
  Future<void> dispose() => _player.dispose();

  static PlaybackProcessingState _mapProcessingState(ProcessingState state) =>
      switch (state) {
        ProcessingState.idle => PlaybackProcessingState.idle,
        ProcessingState.loading => PlaybackProcessingState.loading,
        ProcessingState.buffering => PlaybackProcessingState.buffering,
        ProcessingState.ready => PlaybackProcessingState.ready,
        ProcessingState.completed => PlaybackProcessingState.completed,
      };
}
