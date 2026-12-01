import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:owlsonic/core/services/audio_player/audio_player_service.dart';
import 'package:owlsonic/core/services/audio_player/cloud_stream_audio_source.dart';
import 'package:owlsonic/core/services/cloud/cloud_playback_source.dart';
import 'package:owlsonic/core/services/cloud/signed_url_cache.dart';
import 'package:owlsonic/core/services/playback/just_audio_adapter.dart';
import 'package:owlsonic/core/services/playback/playback_adapter.dart';
import 'package:owlsonic/core/services/playback/playback_controller.dart';
import 'package:owlsonic/core/services/playback/playback_resolver.dart';
import 'package:owlsonic/core/services/playback/playback_snapshot.dart';
import 'package:owlsonic/layers/domain/entities/artist.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_models.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';

import 'support/fake_just_audio_platform.dart';
import 'package:audio_service/audio_service.dart' show MediaItem;

const _appDir = '/app';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PlaybackResolver', () {
    const resolver = PlaybackResolver(appDir: _appDir, cloudEnabled: true);

    test('local track resolves to a file under the app directory', () {
      final result = resolver.resolve(_local('a'));

      expect(result, isA<Resolved>());
      final playable = (result as Resolved).playable;
      expect(playable.kind, PlayableKind.localFile);
      expect(playable.localPath, '/app/a.mp3');
      expect(playable.cloudTrackId, isNull);
    });

    test('cloud track stays lazy and keeps its own file as a candidate', () {
      final withFile =
          (resolver.resolve(_cloud('c', filePath: 'c.mp3')) as Resolved)
              .playable;
      final streamOnly = (resolver.resolve(_cloud('d')) as Resolved).playable;

      expect(withFile.kind, PlayableKind.cloudLazy);
      expect(withFile.localPath, '/app/c.mp3');
      expect(withFile.cloudTrackId, 'c');
      expect(streamOnly.kind, PlayableKind.cloudLazy);
      expect(streamOnly.localPath, isNull);
    });

    test('non-cloud track without filePath is Unplayable, not a crash', () {
      final result = resolver.resolve(_local('x', filePath: null));

      expect(result, isA<Unplayable>());
      expect((result as Unplayable).trackId, 'x');
      expect(result.reason, UnplayableReason.missingFilePath);
    });

    test('without cloud playback a cloud track plays only from its file', () {
      const offline = PlaybackResolver(appDir: _appDir, cloudEnabled: false);

      final local = offline.resolve(_cloud('c', filePath: 'c.mp3'));
      final none = offline.resolve(_cloud('d'));

      expect((local as Resolved).playable.kind, PlayableKind.localFile);
      expect(none, isA<Unplayable>());
    });
  });

  group('PlaybackController', () {
    late _FakeAdapter adapter;
    late PlaybackController controller;

    setUp(() {
      adapter = _FakeAdapter();
      controller = PlaybackController(
        resolver: const PlaybackResolver(appDir: _appDir, cloudEnabled: true),
        adapter: adapter,
      );
    });

    test(
      'delegates transport, volume, loop and shuffle to the adapter',
      () async {
        await controller.play();
        await controller.pause();
        await controller.seek(const Duration(seconds: 5));
        await controller.seekToIndex(2);
        await controller.skipToNext();
        await controller.skipToPrevious();
        await controller.setVolume(.4);
        await controller.setLoopMode(PlaybackLoopMode.all);
        await controller.setShuffleModeEnabled(true);
        await controller.removeQueueItemsAt([1]);
        await controller.clearQueue();

        expect(adapter.calls, [
          'play',
          'pause',
          'seek 0:00:05.000000',
          'seekToIndex 2',
          'skipToNext',
          'skipToPrevious',
          'setVolume 0.4',
          'setLoopMode PlaybackLoopMode.all',
          'setShuffleModeEnabled true',
          'removeQueueItemsAt [1]',
          'clearQueue',
        ]);
      },
    );

    test('setQueue resolves tracks and keeps index and position', () async {
      await controller.setQueue(
        [_local('a'), _cloud('b')],
        index: 1,
        initialPosition: const Duration(seconds: 9),
      );

      expect(adapter.queue.map((p) => p.track.id), ['a', 'b']);
      expect(adapter.queue.map((p) => p.kind), [
        PlayableKind.localFile,
        PlayableKind.cloudLazy,
      ]);
      expect(adapter.index, 1);
      expect(adapter.initialPosition, const Duration(seconds: 9));
    });

    test('appendQueue resolves tracks and skips an empty list', () async {
      await controller.appendQueue(const []);
      expect(adapter.calls, isEmpty);

      await controller.appendQueue([_local('a')]);
      expect(adapter.calls, ['appendQueue 1']);
    });

    test('setQueue with an unplayable track stops and throws', () async {
      await expectLater(
        controller.setQueue([_local('a'), _local('x', filePath: null)]),
        throwsA(isA<PlaybackUnavailable>()),
      );

      expect(adapter.calls, ['stop']);
    });

    test(
      'appendQueue with an unplayable track throws without side effects',
      () async {
        await expectLater(
          controller.appendQueue([_local('x', filePath: null)]),
          throwsA(isA<PlaybackUnavailable>()),
        );

        expect(adapter.calls, isEmpty);
      },
    );

    test('streams and snapshots are the adapter streams', () async {
      expect(controller.positionStream, same(adapter.positionStream));
      expect(controller.indexStream, same(adapter.indexStream));
      expect(controller.playingStream, same(adapter.playingStream));
      expect(controller.processingStream, same(adapter.processingStream));
      expect(controller.durationStream, same(adapter.durationStream));
      expect(controller.snapshots, same(adapter.snapshots));
      expect(controller.shuffleIndices, [2, 0, 1]);
    });

    test('dispose reaches the adapter exactly once', () async {
      await controller.dispose();
      await controller.dispose();

      expect(adapter.disposeCount, 1);
    });
  });

  group('JustAudioAdapter over the real AudioPlayerService', () {
    late FakeJustAudioPlatform platform;
    late int urlFetches;
    late AudioPlayerService service;
    late JustAudioAdapter adapter;
    late PlaybackController controller;

    setUp(() {
      platform = FakeJustAudioPlatform()..install();
      urlFetches = 0;
      service = AudioPlayerService(
        appDir: _appDir,
        cloudPlayback: CloudPlaybackSourceSelector(
          playbackUrls: SignedUrlCache(
            fetch: (_) async {
              urlFetches++;
              return SignedUrl(
                url: Uri.parse('http://127.0.0.1:1/never'),
                expiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
              );
            },
          ),
          fileExists: (_) async => false,
        ),
      );
      adapter = JustAudioAdapter(service);
      controller = PlaybackController(
        resolver: const PlaybackResolver(appDir: _appDir, cloudEnabled: true),
        adapter: adapter,
      );
    });

    tearDown(() async {
      await controller.dispose();
      platform.uninstall();
    });

    test('the whole stack shares one AudioPlayer', () async {
      expect(adapter.snapshot.queueLength, 0);
      await controller.setQueue([_local('a')]);

      expect(platform.players, 1);
      expect(identical(service.rawPlayer, service.rawPlayer), isTrue);
    });

    test('setQueue builds the same sources as Track.toAudioSource', () async {
      await controller.setQueue([
        _local('a'),
        _cloud('b'),
        _cloud('c', filePath: 'c.mp3'),
      ], index: 1);

      final sources = service.rawPlayer.audioSources;
      expect(sources, hasLength(3));
      expect(sources[0], isA<UriAudioSource>());
      expect((sources[0] as UriAudioSource).uri.toFilePath(), '/app/a.mp3');
      expect(sources[1], isA<CloudStreamAudioSource>());
      expect(sources[2], isA<CloudStreamAudioSource>());
      expect((sources[2] as CloudStreamAudioSource).localPath, '/app/c.mp3');
      expect(
        sources
            .map((s) => (s as IndexedAudioSource).tag)
            .cast<MediaItem>()
            .map((m) => m.id),
        ['a', 'b', 'c'],
      );
      expect(service.rawPlayer.currentIndex, 1);
    });

    test(
      'cloud sources stay lazy: no signed URL is fetched for a queue',
      () async {
        await controller.setQueue([_cloud('a'), _cloud('b'), _cloud('c')]);
        await controller.appendQueue([_cloud('d')]);

        expect(service.rawPlayer.audioSources, hasLength(4));
        expect(urlFetches, 0);
      },
    );

    test('append and remove keep the queue in the engine', () async {
      await controller.setQueue([_local('a'), _local('b')]);
      await controller.appendQueue([_local('c'), _local('d')]);
      await controller.removeQueueItemsAt([1, 3]);

      final ids = service.rawPlayer.audioSources.map(
        (s) => ((s as IndexedAudioSource).tag as MediaItem).id,
      );
      expect(ids, ['a', 'c']);
      expect(adapter.snapshot.queueLength, 2);

      await controller.clearQueue();
      expect(service.rawPlayer.audioSources, isEmpty);
    });

    test('moveQueueItem reorders the engine queue', () async {
      await controller.setQueue([_local('a'), _local('b'), _local('c')]);
      List<String> order() => service.rawPlayer.audioSources
          .map((s) => ((s as IndexedAudioSource).tag as MediaItem).id)
          .toList();

      await controller.moveQueueItem(2, 0);
      expect(order(), ['c', 'a', 'b']);
      await controller.moveQueueItem(0, 2);
      expect(order(), ['a', 'b', 'c']);
      expect(
        platform.calls.where((c) => c == 'concatenatingMove'),
        hasLength(2),
      );
      // Which index the engine reports for the playing source after a move
      // comes from the native player, not from just_audio; not covered here.
    });

    test('seekToIndex reaches the engine', () async {
      await controller.setQueue([_local('a'), _local('b'), _local('c')]);
      await controller.seekToIndex(2);
      await pumpEventQueue();

      expect(platform.calls, contains('seek'));
      expect(service.rawPlayer.currentIndex, 2);
    });

    test('shuffle and repeat go through and show in the snapshot', () async {
      await controller.setQueue([_local('a'), _local('b'), _local('c')]);
      await controller.setLoopMode(PlaybackLoopMode.all);
      await controller.setShuffleModeEnabled(true);

      expect(service.rawPlayer.loopMode, LoopMode.all);
      expect(service.rawPlayer.shuffleModeEnabled, isTrue);
      expect(adapter.snapshot.loopMode, PlaybackLoopMode.all);
      expect(adapter.snapshot.shuffleEnabled, isTrue);
      expect(controller.shuffleIndices, unorderedEquals([0, 1, 2]));

      await controller.setShuffleModeEnabled(false);
      await controller.setLoopMode(PlaybackLoopMode.one);
      expect(adapter.snapshot.shuffleEnabled, isFalse);
      expect(adapter.snapshot.loopMode, PlaybackLoopMode.one);
    });

    test('snapshots forward engine changes and stop after cancel', () async {
      final seen = <PlaybackSnapshot>[];
      final sub = controller.snapshots.listen(seen.add);

      await controller.setQueue([_local('a')]);
      await controller.setLoopMode(PlaybackLoopMode.all);
      await pumpEventQueue();

      expect(seen, isNotEmpty);
      expect(seen.last.loopMode, PlaybackLoopMode.all);
      expect(seen.last.queueLength, 1);

      await sub.cancel();
      final count = seen.length;
      await controller.setLoopMode(PlaybackLoopMode.off);
      await pumpEventQueue();
      expect(seen, hasLength(count));
    });

    test('port streams are the service streams (same player)', () async {
      final playing = <bool>[];
      final sub = controller.playingStream.listen(playing.add);
      await pumpEventQueue();
      await sub.cancel();

      expect(playing, [false]);
    });

    test(
      'setQueue with an unplayable track stops the engine and throws',
      () async {
        await controller.setQueue([_local('a')]);

        await expectLater(
          controller.setQueue([_local('x', filePath: null)]),
          throwsA(isA<PlaybackUnavailable>()),
        );

        expect(service.rawPlayer.playing, isFalse);
      },
    );

    test('dispose disposes the shared player once', () async {
      await controller.setQueue([_local('a')]);
      await controller.dispose();
      await controller.dispose();

      expect(platform.calls.where((c) => c == 'dispose'), hasLength(1));
    });
  });
}

Track _local(String id, {String? filePath = ''}) => Track(
  id: id,
  title: id,
  artists: const [Artist(id: 'artist', name: 'Artist')],
  duration: const Duration(minutes: 3),
  source: Source(type: SourceType.localFile, originalUrl: '/$id.mp3'),
  addedAt: DateTime.utc(2026),
  filePath: filePath == '' ? '$id.mp3' : filePath,
);

Track _cloud(String id, {String? filePath}) => Track(
  id: id,
  title: id,
  artists: const [Artist(id: 'artist', name: 'Artist')],
  duration: const Duration(minutes: 3),
  source: Source(type: SourceType.owlsonic, originalUrl: 'owlsonic://$id'),
  addedAt: DateTime.utc(2026),
  filePath: filePath,
);

class _FakeAdapter implements PlaybackAdapter {
  final calls = <String>[];
  List<ResolvedPlayable> queue = const [];
  int index = 0;
  Duration initialPosition = Duration.zero;
  int disposeCount = 0;

  @override
  final positionStream = const Stream<Duration>.empty();
  @override
  final durationStream = const Stream<Duration?>.empty();
  @override
  final playingStream = const Stream<bool>.empty();
  @override
  final indexStream = const Stream<int?>.empty();
  @override
  final processingStream = const Stream<PlaybackProcessingState>.empty();
  @override
  final snapshots = const Stream<PlaybackSnapshot>.empty();
  @override
  PlaybackSnapshot get snapshot => const PlaybackSnapshot();
  @override
  List<int>? get shuffleIndices => const [2, 0, 1];

  @override
  Future<void> play() async => calls.add('play');
  @override
  Future<void> pause() async => calls.add('pause');
  @override
  Future<void> stop() async => calls.add('stop');
  @override
  Future<void> seek(Duration position) async => calls.add('seek $position');
  @override
  Future<void> seekToIndex(int index) async => calls.add('seekToIndex $index');
  @override
  Future<void> skipToNext() async => calls.add('skipToNext');
  @override
  Future<void> skipToPrevious() async => calls.add('skipToPrevious');
  @override
  Future<void> setVolume(double volume) async => calls.add('setVolume $volume');
  @override
  Future<void> setLoopMode(PlaybackLoopMode mode) async =>
      calls.add('setLoopMode $mode');
  @override
  Future<void> setShuffleModeEnabled(bool enabled) async =>
      calls.add('setShuffleModeEnabled $enabled');
  @override
  Future<void> setQueue(
    List<ResolvedPlayable> items, {
    int index = 0,
    Duration initialPosition = Duration.zero,
  }) async {
    queue = items;
    this.index = index;
    this.initialPosition = initialPosition;
  }

  @override
  Future<void> appendQueue(List<ResolvedPlayable> items) async =>
      calls.add('appendQueue ${items.length}');
  @override
  Future<void> removeQueueItemsAt(List<int> indices) async =>
      calls.add('removeQueueItemsAt $indices');
  @override
  Future<void> moveQueueItem(int from, int to) async =>
      calls.add('moveQueueItem $from $to');
  @override
  Future<void> clearQueue() async => calls.add('clearQueue');
  @override
  Future<void> dispose() async => disposeCount++;
}
