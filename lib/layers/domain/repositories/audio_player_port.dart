import 'package:owlsonic/layers/domain/entities/track.dart';

enum PlaybackLoopMode { off, all, one }

enum PlaybackProcessingState { idle, loading, buffering, ready, completed }

abstract class AudioPlayerPort {
  Stream<Duration> get positionStream;
  Stream<Duration?> get durationStream;
  Stream<bool> get playingStream;
  Stream<int?> get indexStream;
  Stream<PlaybackProcessingState> get processingStream;
  List<int>? get shuffleIndices;

  Future<void> play();
  Future<void> pause();
  Future<void> seek(Duration position);
  Future<void> seekToIndex(int index);
  Future<void> skipToNext();
  Future<void> skipToPrevious();
  Future<void> setVolume(double volume);
  Future<void> setLoopMode(PlaybackLoopMode mode);
  Future<void> setShuffleModeEnabled(bool enabled);
  Future<void> setQueue(
    List<Track> tracks, {
    int index = 0,
    Duration initialPosition = Duration.zero,
  });
  Future<void> appendQueue(List<Track> tracks);
  Future<void> removeQueueItemsAt(List<int> indices);
  Future<void> clearQueue();
  Future<void> dispose();
}

/// Optional capability of an [AudioPlayerPort]: reorder the queue in place.
abstract interface class ReorderableQueuePort {
  /// Moves the entry at [from] so it ends up at index [to].
  Future<void> moveQueueItem(int from, int to);
}
