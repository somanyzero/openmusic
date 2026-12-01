import 'dart:async';

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:just_audio/just_audio.dart';
import 'package:owlsonic/core/infrastructure/mappers/track_audio_mapper.dart';
import 'package:owlsonic/core/services/audio_player/audio_player_service.dart';
import 'package:owlsonic/core/services/audio_player/cloud_stream_audio_source.dart';
import 'package:owlsonic/core/services/audio_player/local_provider_stream_proxy.dart';
import 'package:owlsonic/core/services/audio_player/ranged_provider_audio_source.dart';
import 'package:owlsonic/core/services/audio_player/shared_stream_source_factory.dart';
import 'package:owlsonic/core/services/playback/playback_adapter.dart';
import 'package:owlsonic/core/services/playback/playback_resolver.dart';
import 'package:owlsonic/core/services/playback/playback_snapshot.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';

/// [PlaybackAdapter] over the existing [AudioPlayerService]. It reuses the
/// service's single [AudioPlayer]; it never creates another one.
class JustAudioAdapter implements PlaybackAdapter {
  JustAudioAdapter(
    this._service, {
    SharedStreamLocator? sharedStreams,
    Map<String, ProviderStreamResolver> providerStreams = const {},
    ProviderStreamCache? providerStreamCache,
  }) : _sharedStreams = sharedStreams,
       _providerStreams = providerStreams,
       _providerStreamCache = providerStreamCache {
    // Synchronous, like a direct subscription to the player: observers read
    // the same values at the same moment the engine reported them.
    _changes = StreamController<PlaybackSnapshot>.broadcast(
      sync: true,
      onListen: _attach,
      onCancel: _detach,
    );
  }

  final AudioPlayerService _service;
  final SharedStreamLocator? _sharedStreams;
  final Map<String, ProviderStreamResolver> _providerStreams;
  final ProviderStreamCache? _providerStreamCache;
  LocalProviderStreamProxy? _providerProxy;
  late final StreamController<PlaybackSnapshot> _changes;
  final List<StreamSubscription<Object?>> _subscriptions = [];
  bool _disposed = false;

  Future<void> _ensureProviderProxy(List<ResolvedPlayable> items) async {
    if (_disposed ||
        !items.any((item) => item.kind == PlayableKind.providerStream)) {
      return;
    }
    final proxy = _providerProxy ??= LocalProviderStreamProxy(
      resolvers: _providerStreams,
      cache: _providerStreamCache,
    );
    await proxy.ensureStarted();
  }

  bool get hasSharedStreams => _sharedStreams != null;

  bool canPlayDirectProvider(String provider) =>
      _providerStreams.containsKey(provider);

  AudioPlayer get _player => _service.rawPlayer;

  @override
  Stream<Duration> get positionStream => _service.positionStream;
  @override
  Stream<Duration?> get durationStream => _service.durationStream;
  @override
  Stream<bool> get playingStream => _service.playingStream;
  @override
  Stream<int?> get indexStream => _service.indexStream;
  @override
  Stream<PlaybackProcessingState> get processingStream =>
      _service.processingStream;
  @override
  List<int>? get shuffleIndices => _service.shuffleIndices;

  // The queue projection is rebuilt only when just_audio publishes a new
  // sequence list, not on every playback event.
  List<IndexedAudioSource>? _projectedSequence;
  List<PlaybackQueueEntry> _projectedQueue = const [];

  List<PlaybackQueueEntry> _queueEntries(List<IndexedAudioSource> sequence) {
    if (!identical(sequence, _projectedSequence)) {
      _projectedSequence = sequence;
      _projectedQueue = List.unmodifiable(
        sequence.map((s) => s.tag).whereType<MediaItem>().map(_entry),
      );
    }
    return _projectedQueue;
  }

  static PlaybackQueueEntry _entry(MediaItem item) => PlaybackQueueEntry(
    id: item.id,
    title: item.title,
    artist: item.artist,
    album: item.album,
    artUri: item.artUri,
    duration: item.duration,
  );

  @override
  PlaybackSnapshot get snapshot {
    final sequenceState = _player.sequenceState;
    final currentTag = sequenceState.currentSource?.tag;
    return PlaybackSnapshot(
      index: _player.currentIndex,
      queue: _queueEntries(sequenceState.sequence),
      current: currentTag is MediaItem ? _entry(currentTag) : null,
      queueLength: _player.audioSources.length,
      playing: _player.playing,
      processing: switch (_player.processingState) {
        ProcessingState.idle => PlaybackProcessingState.idle,
        ProcessingState.loading => PlaybackProcessingState.loading,
        ProcessingState.buffering => PlaybackProcessingState.buffering,
        ProcessingState.ready => PlaybackProcessingState.ready,
        ProcessingState.completed => PlaybackProcessingState.completed,
      },
      position: _player.position,
      bufferedPosition: _player.bufferedPosition,
      duration: _player.duration,
      speed: _player.speed,
      volume: _player.volume,
      loopMode: switch (_player.loopMode) {
        LoopMode.off => PlaybackLoopMode.off,
        LoopMode.all => PlaybackLoopMode.all,
        LoopMode.one => PlaybackLoopMode.one,
      },
      shuffleEnabled: _player.shuffleModeEnabled,
    );
  }

  @override
  Stream<PlaybackSnapshot> get snapshots => _changes.stream;

  void _attach() {
    if (_subscriptions.isNotEmpty) return;
    void emit(Object? _) {
      if (!_changes.isClosed) _changes.add(snapshot);
    }

    void fail(Object error, StackTrace stackTrace) {
      if (!_changes.isClosed) _changes.addError(error, stackTrace);
    }

    // Exactly the triggers the media session listened to on the raw player.
    // Loop and shuffle changes arrive through sequenceStateStream.
    for (final stream in <Stream<Object?>>[
      _player.playbackEventStream,
      _player.playingStream,
      _player.sequenceStateStream,
      _player.durationStream,
    ]) {
      _subscriptions.add(stream.listen(emit, onError: fail));
    }
  }

  Future<void> _detach() async {
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    _subscriptions.clear();
  }

  AudioSource _toSource(ResolvedPlayable item) {
    final tag = item.track.toMediaItem();
    switch (item.kind) {
      case PlayableKind.cloudLazy:
        final selector = _service.cloudPlayback;
        if (selector == null) {
          throw StateError('Cloud playback is not configured');
        }
        return CloudStreamAudioSource(
          trackId: item.cloudTrackId!,
          localPath: item.localPath,
          selector: selector,
          tag: tag,
        );
      case PlayableKind.sharedStream:
        final locator = _sharedStreams;
        if (locator == null) {
          throw StateError('Shared playback is not configured');
        }
        return buildSharedStreamSource(
          (item.providerItem ?? item.assetItem)!,
          locator,
          tag: tag,
        );
      case PlayableKind.providerStream:
        final ref = item.directItem!;
        final resolver = _providerStreams[ref.provider];
        if (resolver == null) {
          throw StateError('Provider playback is not configured');
        }
        final proxyUri = _providerProxy?.uriFor(
          ref.provider,
          ref.providerTrackId,
        );
        if (proxyUri != null) {
          return AudioSource.uri(proxyUri, tag: tag);
        }
        return RangedProviderAudioSource(
          providerTrackId: ref.providerTrackId,
          resolver: resolver,
          streamCache: _providerStreamCache,
          tag: tag,
        );
      case PlayableKind.localFile:
        return AudioSource.file(item.localPath!, tag: tag);
    }
  }

  List<ResolvedPlayable> _lastItems = const [];

  @override
  Future<void> play() {
    _prewarmNextCloudTrack();
    return _service.play();
  }

  void _prewarmNextCloudTrack() {
    final selector = _service.cloudPlayback;
    if (selector == null || _lastItems.isEmpty) return;
    final currentIdx = _player.currentIndex;
    if (currentIdx == null) return;
    final nextIdx = currentIdx + 1;
    if (nextIdx >= 0 && nextIdx < _lastItems.length) {
      final next = _lastItems[nextIdx];
      if (next.kind == PlayableKind.cloudLazy && next.cloudTrackId != null) {
        selector.prewarm(next.cloudTrackId!, localPath: next.localPath);
      }
    }
  }

  @override
  Future<void> pause() => _service.pause();
  @override
  Future<void> stop() => _player.stop();
  @override
  Future<void> seek(Duration position) => _service.seek(position);
  @override
  Future<void> seekToIndex(int index) => _service.seekToIndex(index);
  @override
  Future<void> skipToNext() => _service.skipToNext();
  @override
  Future<void> skipToPrevious() => _service.skipToPrevious();
  @override
  Future<void> setVolume(double volume) => _service.setVolume(volume);
  @override
  Future<void> setLoopMode(PlaybackLoopMode mode) => _service.setLoopMode(mode);
  @override
  Future<void> setShuffleModeEnabled(bool enabled) =>
      _service.setShuffleModeEnabled(enabled);

  @override
  Future<void> setQueue(
    List<ResolvedPlayable> items, {
    int index = 0,
    Duration initialPosition = Duration.zero,
  }) async {
    _lastItems = List<ResolvedPlayable>.of(items, growable: false);
    await _ensureProviderProxy(items);
    String? activeDirectFilePath;
    if (index >= 0 && index < items.length) {
      final active = items[index];
      if (active.kind == PlayableKind.providerStream &&
          active.directItem != null) {
        final ref = active.directItem!;
        final resolver = _providerStreams[ref.provider];
        if (resolver != null) {
          final cache = _providerStreamCache ?? ProviderStreamCache.shared;
          await cache.acquire(resolver, ref.providerTrackId);
        }
      } else if (active.kind == PlayableKind.cloudLazy &&
          active.cloudTrackId != null) {
        final selector = _service.cloudPlayback;
        if (selector != null) {
          activeDirectFilePath = await selector.resolveLocalPath(
            localPath: active.localPath,
            cloudTrackId: active.cloudTrackId,
          );
        }
      }
    }
    final sources = List<AudioSource>.generate(items.length, (i) {
      if (i == index && activeDirectFilePath != null) {
        return AudioSource.file(
          activeDirectFilePath,
          tag: items[i].track.toMediaItem(),
        );
      }
      return _toSource(items[i]);
    }, growable: false);
    await _service.setSources(
      sources,
      index: index,
      initialPosition: initialPosition,
    );
  }

  @override
  Future<void> appendQueue(List<ResolvedPlayable> items) async {
    await _ensureProviderProxy(items);
    await _service.appendSources(items.map(_toSource).toList());
  }

  @override
  Future<void> removeQueueItemsAt(List<int> indices) =>
      _service.removeQueueItemsAt(indices);
  @override
  Future<void> moveQueueItem(int from, int to) =>
      _service.moveQueueItem(from, to);
  @override
  Future<void> clearQueue() => _service.clearQueue();

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _detach();
    await _providerProxy?.close();
    await _changes.close();
    await _service.dispose();
  }
}
