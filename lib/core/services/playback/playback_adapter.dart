import 'package:owlsonic/core/services/playback/playback_resolver.dart';
import 'package:owlsonic/core/services/playback/playback_snapshot.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';

/// One playback engine behind [PlaybackController]. Mirrors the operations of
/// [AudioPlayerPort], but takes already resolved items. In Phase 1a the engine
/// owns the queue, its index and the shuffle order.
abstract class PlaybackAdapter implements PlaybackStateSource {
  Stream<Duration> get positionStream;
  Stream<Duration?> get durationStream;
  Stream<bool> get playingStream;
  Stream<int?> get indexStream;
  Stream<PlaybackProcessingState> get processingStream;
  List<int>? get shuffleIndices;

  @override
  PlaybackSnapshot get snapshot;
  @override
  Stream<PlaybackSnapshot> get snapshots;

  Future<void> play();
  Future<void> pause();
  Future<void> stop();
  Future<void> seek(Duration position);
  Future<void> seekToIndex(int index);
  Future<void> skipToNext();
  Future<void> skipToPrevious();
  Future<void> setVolume(double volume);
  Future<void> setLoopMode(PlaybackLoopMode mode);
  Future<void> setShuffleModeEnabled(bool enabled);
  Future<void> setQueue(
    List<ResolvedPlayable> items, {
    int index = 0,
    Duration initialPosition = Duration.zero,
  });
  Future<void> appendQueue(List<ResolvedPlayable> items);
  Future<void> removeQueueItemsAt(List<int> indices);
  Future<void> moveQueueItem(int from, int to);
  Future<void> clearQueue();
  Future<void> dispose();
}
