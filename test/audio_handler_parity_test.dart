import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/audio_player/audio_player_service.dart';
import 'package:owlsonic/core/services/audio_player/owlsonic_audio_handler.dart';
import 'package:owlsonic/core/services/audio_player/playback_command_bus_impl.dart';
import 'package:owlsonic/core/services/cloud/cloud_playback_source.dart';
import 'package:owlsonic/core/services/cloud/signed_url_cache.dart';
import 'package:owlsonic/core/services/playback/just_audio_adapter.dart';
import 'package:owlsonic/core/services/playback/playback_controller.dart';
import 'package:owlsonic/core/services/playback/playback_resolver.dart';
import 'package:owlsonic/layers/domain/entities/artist.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_models.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';
import 'package:owlsonic/layers/domain/repositories/playback_command_bus.dart';

import 'support/fake_just_audio_platform.dart';
import 'support/legacy_audio_handler.dart';

/// Phase 1b characterization: the decoupled handler must publish the same
/// media session state as the Phase 1a handler that read the raw player. Both
/// observe the same single AudioPlayer, driven through the real service with a
/// fake platform plugin.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeJustAudioPlatform platform;
  late AudioPlayerService service;
  late PlaybackController controller;
  late PlaybackCommandBusImpl legacyBus;
  late PlaybackCommandBusImpl bus;
  late LegacyReferenceAudioHandler legacy;
  late OwlsonicAudioHandler handler;
  late _Recorder legacyLog;
  late _Recorder newLog;

  setUp(() {
    platform = FakeJustAudioPlatform()..install();
    service = AudioPlayerService(
      appDir: '/app',
      cloudPlayback: CloudPlaybackSourceSelector(
        playbackUrls: SignedUrlCache(
          fetch: (_) async => SignedUrl(
            url: Uri.parse('http://127.0.0.1:1/never'),
            expiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
          ),
        ),
        fileExists: (_) async => false,
      ),
    );
    controller = PlaybackController(
      resolver: const PlaybackResolver(appDir: '/app', cloudEnabled: true),
      adapter: JustAudioAdapter(service),
    );
    legacyBus = PlaybackCommandBusImpl();
    bus = PlaybackCommandBusImpl();
    legacy = LegacyReferenceAudioHandler(player: service, commands: legacyBus);
    handler = OwlsonicAudioHandler(playback: controller, commands: bus);
    legacyLog = _Recorder(legacy);
    newLog = _Recorder(handler);
  });

  tearDown(() async {
    await legacyLog.cancel();
    await newLog.cancel();
    await handler.dispose();
    await legacy.dispose();
    await controller.dispose();
    // close() of a never-listened single-subscription controller only
    // completes once someone listens, so these are not awaited.
    unawaited(bus.dispose());
    unawaited(legacyBus.dispose());
    platform.uninstall();
  });

  /// Lets the engine and both handlers settle, then compares what the media
  /// session currently shows.
  Future<void> expectParity(String step) async {
    await pumpEventQueue();
    expect(
      _view(handler),
      _view(legacy),
      reason: 'media session state differs after: $step',
    );
    final drift =
        handler.playbackState.value.updatePosition -
        legacy.playbackState.value.updatePosition;
    expect(
      drift.abs(),
      lessThan(const Duration(milliseconds: 100)),
      reason: 'reported position differs after: $step',
    );
  }

  test('initial state matches the old handler', () async {
    await expectParity('construction');
    expect(handler.playbackState.value.processingState, isNotNull);
    expect(handler.queue.value, isEmpty);
    expect(handler.mediaItem.value, isNull);
  });

  test('queue order, current index and metadata match', () async {
    await controller.setQueue([_t('a'), _t('b'), _t('c')], index: 1);
    await expectParity('setQueue');

    expect(handler.queue.value.map((m) => m.id), ['a', 'b', 'c']);
    expect(handler.playbackState.value.queueIndex, 1);
    expect(handler.mediaItem.value?.id, 'b');
    expect(handler.mediaItem.value?.title, 'title b');
    expect(handler.mediaItem.value?.artist, 'Artist');
  });

  test('artwork URIs are filtered exactly as before', () async {
    await controller.setQueue([
      _t('web', image: 'https://img.example/a.jpg'),
      _t('file', image: 'file:///covers/a.jpg'),
      _t('cloud', image: 'owlsonic://cover/1'),
      _t('none'),
    ]);
    await expectParity('artwork');

    expect(handler.queue.value.map((m) => m.artUri?.toString()), [
      'https://img.example/a.jpg',
      'file:///covers/a.jpg',
      null,
      null,
    ]);
  });

  test('cloud tracks appear in the queue with their metadata', () async {
    await controller.setQueue([_t('a'), _cloud('c')], index: 1);
    await expectParity('cloud queue');

    expect(handler.mediaItem.value?.id, 'c');
  });

  test('play and pause propagate', () async {
    await controller.setQueue([_t('a'), _t('b')]);
    await controller.play();
    await expectParity('play');
    expect(handler.playbackState.value.playing, isTrue);
    expect(handler.playbackState.value.controls, contains(MediaControl.pause));

    await controller.pause();
    await expectParity('pause');
    expect(handler.playbackState.value.playing, isFalse);
    expect(handler.playbackState.value.controls, contains(MediaControl.play));
  });

  test('loading, buffering, ready and completed propagate', () async {
    await controller.setQueue([_t('a')]);
    final expected = {
      1: AudioProcessingState.loading,
      2: AudioProcessingState.buffering,
      3: AudioProcessingState.ready,
      4: AudioProcessingState.completed,
    };
    for (final entry in expected.entries) {
      platform.emit(processingState: entry.key);
      await expectParity('processing state ${entry.key}');
      expect(handler.playbackState.value.processingState, entry.value);
    }
  });

  test('position, buffered position and real duration propagate', () async {
    await controller.setQueue([_t('a')]);
    platform.emit(
      position: const Duration(seconds: 30),
      buffered: const Duration(seconds: 90),
      duration: const Duration(seconds: 200),
    );
    await expectParity('position');

    expect(
      handler.playbackState.value.bufferedPosition,
      const Duration(seconds: 90),
    );
    expect(handler.mediaItem.value?.duration, const Duration(seconds: 200));
  });

  test('seek and index navigation match', () async {
    await controller.setQueue([_t('a'), _t('b'), _t('c')]);
    await controller.seekToIndex(2);
    await expectParity('seekToIndex');
    expect(handler.playbackState.value.queueIndex, 2);
    expect(handler.mediaItem.value?.id, 'c');

    await controller.seek(const Duration(seconds: 12));
    await expectParity('seek');
  });

  test('shuffle and repeat match', () async {
    await controller.setQueue([_t('a'), _t('b'), _t('c')]);
    await controller.setLoopMode(PlaybackLoopMode.all);
    await expectParity('repeat all');
    expect(handler.playbackState.value.repeatMode, AudioServiceRepeatMode.all);

    await controller.setLoopMode(PlaybackLoopMode.one);
    await expectParity('repeat one');
    await controller.setShuffleModeEnabled(true);
    await expectParity('shuffle on');
    expect(
      handler.playbackState.value.shuffleMode,
      AudioServiceShuffleMode.all,
    );

    await controller.setShuffleModeEnabled(false);
    await controller.setLoopMode(PlaybackLoopMode.off);
    await expectParity('shuffle and repeat off');
  });

  test('queue replacement, append and removal match', () async {
    await controller.setQueue([_t('a'), _t('b')]);
    await controller.appendQueue([_t('c'), _t('d')]);
    await expectParity('append');
    expect(handler.queue.value.map((m) => m.id), ['a', 'b', 'c', 'd']);

    await controller.removeQueueItemsAt([1]);
    await expectParity('remove');
    expect(handler.queue.value.map((m) => m.id), ['a', 'c', 'd']);

    await controller.setQueue([_t('x'), _t('y')]);
    await expectParity('replace');
    expect(handler.queue.value.map((m) => m.id), ['x', 'y']);

    await controller.clearQueue();
    await pumpEventQueue();
    expect(handler.queue.value, isEmpty);
    expect(handler.mediaItem.value, isNull);
  });

  test('no duplicated or missing queue and media item notifications', () async {
    await controller.setQueue([_t('a'), _t('b')]);
    await controller.appendQueue([_t('c')]);
    await controller.seekToIndex(1);
    await controller.setLoopMode(PlaybackLoopMode.all);
    platform.emit(index: 1, duration: const Duration(seconds: 200));
    await controller.removeQueueItemsAt([0]);
    await pumpEventQueue();

    expect(
      newLog.queues.map((q) => q.map((m) => m.id).toList()).toList(),
      legacyLog.queues.map((q) => q.map((m) => m.id).toList()).toList(),
    );
    expect(
      newLog.items.map((m) => m?.id).toList(),
      legacyLog.items.map((m) => m?.id).toList(),
    );
    expect(newLog.items.map((m) => m?.duration).toList(), [
      for (final item in legacyLog.items) item?.duration,
    ]);
    // Every state the old handler showed was also shown (consecutive repeats
    // ignored), and nothing extra was invented.
    expect(_distinct(newLog.states), _distinct(legacyLog.states));
  });

  test('a track queued twice keeps its own queue positions', () async {
    await controller.setQueue([_t('a'), _t('b'), _t('a')]);
    await controller.seekToIndex(2);
    await expectParity('second occurrence');

    expect(handler.queue.value.map((m) => m.id), ['a', 'b', 'a']);
    expect(handler.playbackState.value.queueIndex, 2);
    expect(handler.mediaItem.value?.id, 'a');

    await controller.seekToIndex(1);
    await expectParity('between occurrences');
    expect(handler.mediaItem.value?.id, 'b');
  });

  group('system commands', () {
    test(
      'forward through the command bus without touching the player',
      () async {
        await controller.setQueue([_t('a'), _t('b')]);
        final received = <PlaybackCommand>[];
        final sub = bus.commands.listen(received.add);

        await handler.play();
        await handler.pause();
        await handler.skipToNext();
        await handler.skipToPrevious();
        await handler.seek(const Duration(seconds: 7));
        await handler.skipToQueueItem(1);
        await handler.stop();
        await pumpEventQueue();

        expect(received.map((c) => c.runtimeType), [
          PlayRequested,
          PauseRequested,
          SkipNextRequested,
          SkipPreviousRequested,
          SeekRequested,
          QueueItemRequested,
          StopRequested,
        ]);
        expect(
          (received[4] as SeekRequested).position,
          const Duration(seconds: 7),
        );
        expect((received[5] as QueueItemRequested).index, 1);
        expect(controller.snapshot.playing, isFalse);
        expect(controller.snapshot.index, 0);
        await sub.cancel();
      },
    );

    test(
      'cold-start commands sent before PlayerBloc listens are kept',
      () async {
        await handler.play();
        await handler.skipToNext();

        final received = <PlaybackCommand>[];
        final sub = bus.commands.listen(received.add);
        await pumpEventQueue();

        expect(received.map((c) => c.runtimeType), [
          PlayRequested,
          SkipNextRequested,
        ]);
        await sub.cancel();
      },
    );
  });

  group('lifecycle', () {
    test(
      'the whole stack, old and new handler included, shares one player',
      () async {
        await controller.setQueue([_t('a')]);

        expect(platform.players, 1);
      },
    );

    test('the handler no longer reads the raw player or just_audio', () {
      final source = File(
        'lib/core/services/audio_player/owlsonic_audio_handler.dart',
      ).readAsStringSync();

      expect(source, isNot(contains('rawPlayer')));
      expect(source, isNot(contains('package:just_audio')));
      expect(source, isNot(contains('AudioPlayerService')));
    });

    test(
      'dispose stops mirroring but leaves the shared player alive',
      () async {
        await controller.setQueue([_t('a'), _t('b')]);
        await handler.dispose();
        await handler.dispose();
        final before = _view(handler);

        await controller.seekToIndex(1);
        await pumpEventQueue();

        expect(_view(handler), before);
        expect(platform.calls, isNot(contains('dispose')));
        // The controller still works and still delivers snapshots to others.
        final seen = <int?>[];
        final sub = controller.snapshots.listen((s) => seen.add(s.index));
        platform.emit(index: 0);
        await pumpEventQueue();
        await sub.cancel();
        expect(seen, isNotEmpty);
      },
    );

    test(
      'engine subscriptions are shared, released and re-attachable',
      () async {
        await controller.setQueue([_t('a')]);
        final first = controller.snapshots.listen((_) {});
        final second = controller.snapshots.listen((_) {});
        await first.cancel();
        await second.cancel();
        await handler.dispose();

        final seen = <int>[];
        final sub = controller.snapshots.listen((s) => seen.add(s.queueLength));
        await controller.appendQueue([_t('b')]);
        await pumpEventQueue();
        await sub.cancel();

        expect(seen, isNotEmpty);
        expect(seen.last, 2);
      },
    );
  });
}

Track _t(String id, {String? image}) => Track(
  id: id,
  title: 'title $id',
  artists: const [Artist(id: 'artist', name: 'Artist')],
  album: 'album $id',
  duration: const Duration(minutes: 3),
  source: Source(type: SourceType.localFile, originalUrl: '/$id.mp3'),
  addedAt: DateTime.utc(2026),
  filePath: '$id.mp3',
  imageUrl: image,
);

Track _cloud(String id) => Track(
  id: id,
  title: 'title $id',
  artists: const [Artist(id: 'artist', name: 'Artist')],
  duration: const Duration(minutes: 3),
  source: Source(type: SourceType.owlsonic, originalUrl: 'owlsonic://$id'),
  addedAt: DateTime.utc(2026),
);

Iterable<T> _distinct<T>(Iterable<T> values) sync* {
  Object? last;
  var first = true;
  for (final value in values) {
    if (first || last != value) yield value;
    first = false;
    last = value;
  }
}

String _item(MediaItem? m) => m == null
    ? 'null'
    : '${m.id}|${m.title}|${m.artist}|${m.album}|${m.artUri}|${m.duration}';

String _state(PlaybackState s, {bool withPosition = true}) => [
  s.controls.map((c) => c.androidIcon).join(','),
  s.systemActions.map((a) => a.name).toList()..sort(),
  s.androidCompactActionIndices,
  s.processingState.name,
  s.playing,
  if (withPosition) s.updatePosition.inMilliseconds,
  s.bufferedPosition.inMilliseconds,
  s.speed,
  s.queueIndex,
  s.repeatMode.name,
  s.shuffleMode.name,
].join('|');

/// Everything the OS media session can currently see.
///
/// The position is left out here: while playing it is read from the wall
/// clock, and the two handlers read it a millisecond apart.
String _view(BaseAudioHandler h) =>
    '${_state(h.playbackState.value, withPosition: false)}\n${_item(h.mediaItem.value)}\n'
    '${h.queue.value.map(_item).join(';')}';

class _Recorder {
  _Recorder(BaseAudioHandler handler) {
    _subs = [
      handler.playbackState.skip(1).listen((s) => states.add(_state(s))),
      handler.mediaItem.skip(1).listen(items.add),
      handler.queue.skip(1).listen(queues.add),
    ];
  }

  late final List<StreamSubscription<Object?>> _subs;
  final states = <String>[];
  final items = <MediaItem?>[];
  final queues = <List<MediaItem>>[];

  Future<void> cancel() async {
    for (final sub in _subs) {
      await sub.cancel();
    }
  }
}
