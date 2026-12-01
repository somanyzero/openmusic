import 'package:owlsonic/core/services/cloud/cloud_playback_source.dart';
import 'package:owlsonic/core/services/playback/just_audio_adapter.dart';
import 'package:owlsonic/core/services/playback/playback_adapter.dart';
import 'package:owlsonic/core/services/playback/playback_resolver.dart';
import 'package:owlsonic/core/services/playback/playback_snapshot.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';

/// Optional synchronous playability check exposed by [PlaybackController] so
/// callers such as `PlayerBloc._onRestore` can drop individual unplayable items
/// without failing the whole queue.
abstract interface class PlayabilityFilterPort {
  bool canPlay(Track track);
}

/// Compatibility implementation of [AudioPlayerPort] for PlayerBloc. It
/// resolves tracks and delegates to the active [PlaybackAdapter]; streams are
/// passed through untouched, so listeners see exactly what the engine emits.
class PlaybackController
    implements
        AudioPlayerPort,
        PlaybackStateSource,
        ReorderableQueuePort,
        PlayabilityFilterPort {
  PlaybackController({
    required PlaybackResolver resolver,
    required PlaybackAdapter adapter,
    bool Function(String provider)? canPlayDirectProvider,
  }) : _resolver = resolver,
       _adapter = adapter,
       _canPlayDirectProvider = canPlayDirectProvider;

  final PlaybackResolver _resolver;
  final PlaybackAdapter _adapter;
  final bool Function(String provider)? _canPlayDirectProvider;
  bool _disposed = false;

  @override
  bool canPlay(Track track) {
    switch (_resolver.resolve(track)) {
      case Unplayable():
        return false;
      case Resolved(:final playable):
        if (playable.kind == PlayableKind.providerStream) {
          final provider = playable.directItem?.provider;
          if (provider == null) return false;
          if (_canPlayDirectProvider != null) {
            return _canPlayDirectProvider(provider);
          }
          final adapter = _adapter;
          if (adapter is JustAudioAdapter) {
            return adapter.canPlayDirectProvider(provider);
          }
        } else if (playable.kind == PlayableKind.sharedStream) {
          final adapter = _adapter;
          if (adapter is JustAudioAdapter && !adapter.hasSharedStreams) {
            return false;
          }
        }
        return true;
    }
  }

  @override
  PlaybackSnapshot get snapshot => _adapter.snapshot;
  @override
  Stream<PlaybackSnapshot> get snapshots => _adapter.snapshots;

  @override
  Stream<Duration> get positionStream => _adapter.positionStream;
  @override
  Stream<Duration?> get durationStream => _adapter.durationStream;
  @override
  Stream<bool> get playingStream => _adapter.playingStream;
  @override
  Stream<int?> get indexStream => _adapter.indexStream;
  @override
  Stream<PlaybackProcessingState> get processingStream =>
      _adapter.processingStream;
  @override
  List<int>? get shuffleIndices => _adapter.shuffleIndices;

  @override
  Future<void> play() => _adapter.play();
  @override
  Future<void> pause() => _adapter.pause();
  @override
  Future<void> seek(Duration position) => _adapter.seek(position);
  @override
  Future<void> seekToIndex(int index) => _adapter.seekToIndex(index);
  @override
  Future<void> skipToNext() => _adapter.skipToNext();
  @override
  Future<void> skipToPrevious() => _adapter.skipToPrevious();
  @override
  Future<void> setVolume(double volume) => _adapter.setVolume(volume);
  @override
  Future<void> setLoopMode(PlaybackLoopMode mode) => _adapter.setLoopMode(mode);
  @override
  Future<void> setShuffleModeEnabled(bool enabled) =>
      _adapter.setShuffleModeEnabled(enabled);

  @override
  Future<void> setQueue(
    List<Track> tracks, {
    int index = 0,
    Duration initialPosition = Duration.zero,
  }) async {
    final List<ResolvedPlayable> items;
    try {
      items = _resolveAll(tracks);
    } on PlaybackUnavailable {
      // The old service stopped the player before it mapped the tracks, so a
      // bad track left playback stopped. Keep that.
      await _adapter.stop();
      rethrow;
    }
    await _adapter.setQueue(
      items,
      index: index,
      initialPosition: initialPosition,
    );
  }

  @override
  Future<void> appendQueue(List<Track> tracks) async {
    if (tracks.isEmpty) return;
    await _adapter.appendQueue(_resolveAll(tracks));
  }

  @override
  Future<void> removeQueueItemsAt(List<int> indices) =>
      _adapter.removeQueueItemsAt(indices);
  @override
  Future<void> moveQueueItem(int from, int to) =>
      _adapter.moveQueueItem(from, to);
  @override
  Future<void> clearQueue() => _adapter.clearQueue();

  /// Disposes the adapter, and with it the shared player, exactly once.
  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _adapter.dispose();
  }

  List<ResolvedPlayable> _resolveAll(List<Track> tracks) {
    final items = <ResolvedPlayable>[];
    for (final track in tracks) {
      switch (_resolver.resolve(track)) {
        case Resolved(:final playable):
          if (!canPlay(track)) {
            final reason = playable.kind == PlayableKind.providerStream
                ? UnplayableReason.providerPlaybackUnavailable
                : UnplayableReason.sharedPlaybackUnavailable;
            throw PlaybackUnavailable(reason.name);
          }
          items.add(playable);
        case Unplayable(:final reason):
          throw PlaybackUnavailable(reason.name);
      }
    }
    return items;
  }
}
