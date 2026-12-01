import 'dart:async';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/audio_player/playback_command_bus_impl.dart';
import 'package:owlsonic/core/telemetry/analytics_tracker.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/repositories/playback_session_repository_impl.dart';
import 'package:owlsonic/layers/domain/entities/artist.dart';
import 'package:owlsonic/layers/domain/entities/listening_summary.dart';
import 'package:owlsonic/layers/domain/entities/playback_session.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';
import 'package:owlsonic/layers/domain/repositories/listening_checkpoint_repository.dart';
import 'package:owlsonic/layers/domain/repositories/listening_summary_repository.dart';
import 'package:owlsonic/layers/domain/repositories/playback_session_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:owlsonic/layers/domain/services/listening_tracker.dart';
import 'package:owlsonic/layers/domain/usecases/build_playback_queue_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/restore_playback_session_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/save_listening_summary_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/skip_track_use_case.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';

/// Queue slots: the same track may be queued several times, and every slot
/// keeps its own id through storage, reordering, shuffle and restart.
void main() {
  late AppDatabase database;
  late PlaybackSessionRepositoryImpl sessions;

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    sessions = PlaybackSessionRepositoryImpl(database);
    for (final id in ['a', 'b', 'c']) {
      await database
          .into(database.trackTable)
          .insert(
            TrackTableCompanion.insert(
              id: id,
              title: id,
              sourceType: 'localFile',
              sourceUri: '/$id.mp3',
              pathToFile: Value('$id.mp3'),
            ),
          );
    }
  });

  tearDown(() => database.close());

  PlaybackSession session(
    List<String> trackIds, {
    List<String>? slots,
    int index = 0,
    String? current,
    String? currentTrack,
    Duration position = Duration.zero,
    bool shuffle = false,
    PlaybackLoopMode loop = PlaybackLoopMode.off,
  }) => PlaybackSession(
    queueTrackIds: trackIds,
    queueItemIds: slots,
    currentTrackId: currentTrack ?? trackIds[index],
    currentQueueItemId: current,
    currentQueuePosition: index,
    position: position,
    shuffleEnabled: shuffle,
    loopMode: loop,
    updatedAt: DateTime.utc(2026),
  );

  group('session storage', () {
    test('[A, B, A] is stored as three distinct slots in order', () async {
      await sessions.replace(
        session(
          ['a', 'b', 'a'],
          slots: ['s1', 's2', 's3'],
          index: 2,
          current: 's3',
        ),
      );

      final loaded = await sessions.load();

      expect(loaded!.queueTrackIds, ['a', 'b', 'a']);
      expect(loaded.queueItemIds, ['s1', 's2', 's3']);
      expect(loaded.currentQueueItemId, 's3');
      expect(loaded.currentQueuePosition, 2);
    });

    test(
      'a session without slot ids gets unique ones, even for duplicates',
      () async {
        await sessions.replace(session(['a', 'a', 'b'], index: 1));

        final loaded = await sessions.load();

        expect(loaded!.queueItemIds, hasLength(3));
        expect(loaded.queueItemIds!.toSet(), hasLength(3));
        expect(loaded.currentQueueItemId, loaded.queueItemIds![1]);
      },
    );

    test('repeated or missing slot ids are rejected', () async {
      await expectLater(
        sessions.replace(session(['a', 'b'], slots: ['s', 's'])),
        throwsArgumentError,
      );
      await expectLater(
        sessions.replace(session(['a', 'b'], slots: ['s'])),
        throwsArgumentError,
      );
      expect(await sessions.load(), isNull);
    });

    test(
      'updatePlayback moves the current slot without touching the queue',
      () async {
        await sessions.replace(
          session(['a', 'b', 'a'], slots: ['s1', 's2', 's3'], current: 's1'),
        );

        await sessions.updatePlayback(
          session(
            ['a', 'b', 'a'],
            slots: ['s1', 's2', 's3'],
            index: 2,
            current: 's3',
            position: const Duration(seconds: 30),
            shuffle: true,
            loop: PlaybackLoopMode.all,
          ),
        );

        final loaded = await sessions.load();
        expect(loaded!.queueItemIds, ['s1', 's2', 's3']);
        expect(loaded.currentQueueItemId, 's3');
        expect(loaded.position, const Duration(seconds: 30));
        expect(loaded.shuffleEnabled, isTrue);
        expect(loaded.loopMode, PlaybackLoopMode.all);
      },
    );

    test('deleting a track removes only its slots', () async {
      await sessions.replace(
        session(
          ['a', 'b', 'a'],
          slots: ['s1', 's2', 's3'],
          index: 1,
          current: 's2',
        ),
      );

      await (database.delete(
        database.trackTable,
      )..where((t) => t.id.equals('a'))).go();

      final loaded = await sessions.load();
      expect(loaded!.queueTrackIds, ['b']);
      expect(loaded.queueItemIds, ['s2']);
    });
  });

  group('restore use case', () {
    final tracks = {
      for (final id in ['a', 'b', 'c']) id: _track(id),
    };
    RestorePlaybackSessionUseCase restore([Map<String, Track>? available]) =>
        RestorePlaybackSessionUseCase(
          sessions: sessions,
          tracks: _MemoryTracks((available ?? tracks).values.toList()),
        );

    test('restores [A, B, A] with the second A selected', () async {
      await sessions.replace(
        session(
          ['a', 'b', 'a'],
          slots: ['s1', 's2', 's3'],
          index: 2,
          current: 's3',
          position: const Duration(seconds: 40),
        ),
      );

      final restored = await restore()();

      expect(restored!.tracks.map((t) => t.id), ['a', 'b', 'a']);
      expect(restored.queueItemIds, ['s1', 's2', 's3']);
      expect(restored.startIndex, 2);
      expect(restored.position, const Duration(seconds: 40));
    });

    test(
      'the current slot wins over the first slot of the same track',
      () async {
        await sessions.replace(
          session(['a', 'a'], slots: ['s1', 's2'], index: 1, current: 's2'),
        );

        expect((await restore()())!.startIndex, 1);
      },
    );

    test(
      'a session saved before slot ids resolves the slot by position',
      () async {
        await database.customStatement(
          'UPDATE playback_session_table SET current_queue_item_id = NULL',
        );
        await sessions.replace(
          session(['a', 'b', 'a'], slots: ['s1', 's2', 's3'], index: 2),
        );
        await database.customStatement(
          'UPDATE playback_session_table SET current_queue_item_id = NULL',
        );

        final restored = await restore()();

        expect(restored!.startIndex, 2);
        expect(restored.queueItemIds, ['s1', 's2', 's3']);
      },
    );

    test('an unavailable track drops its slots and keeps the others', () async {
      await sessions.replace(
        session(
          ['a', 'b', 'a', 'c'],
          slots: ['s1', 's2', 's3', 's4'],
          index: 3,
          current: 's4',
        ),
      );

      final restored = await restore({'a': tracks['a']!, 'c': tracks['c']!})();

      expect(restored!.tracks.map((t) => t.id), ['a', 'a', 'c']);
      expect(restored.queueItemIds, ['s1', 's3', 's4']);
      expect(restored.startIndex, 2);
      final saved = await sessions.load();
      expect(saved!.queueItemIds, ['s1', 's3', 's4']);
      expect(saved.currentQueueItemId, 's4');
    });

    test(
      'a vanished current slot falls back to its track and position',
      () async {
        await sessions.replace(
          session(
            ['a', 'b', 'a'],
            slots: ['s1', 's2', 's3'],
            index: 2,
            current: 'gone',
          ),
        );

        expect((await restore()())!.startIndex, 2);
      },
    );
  });

  group('slot id lifecycle', () {
    final tracks = [_track('a'), _track('b'), _track('c')];

    test('restoring reuses saved ids and never mints', () async {
      await sessions.replace(
        session(
          ['a', 'b', 'a'],
          slots: ['s1', 's2', 's3'],
          index: 2,
          current: 's3',
        ),
      );
      var minted = 0;
      final restore = RestorePlaybackSessionUseCase(
        sessions: sessions,
        tracks: _MemoryTracks(tracks),
        newQueueItemId: () => 'minted-${++minted}',
      );

      final first = await restore();
      final second = await restore();
      final third = await restore();

      expect(minted, 0);
      for (final restored in [first, second, third]) {
        expect(restored!.queueItemIds, ['s1', 's2', 's3']);
        expect(restored.startIndex, 2);
      }
      final saved = await sessions.load();
      expect(saved!.queueItemIds, ['s1', 's2', 's3']);
      expect(saved.currentQueueItemId, 's3');
    });

    test(
      'a session without ids gets them once, persisted and then stable',
      () async {
        final store = _MemorySessions(
          session(['a', 'b', 'a'], index: 2, currentTrack: 'a'),
        );
        var minted = 0;
        final restore = RestorePlaybackSessionUseCase(
          sessions: store,
          tracks: _MemoryTracks(tracks),
          newQueueItemId: () => 'gen-${++minted}',
        );

        final first = await restore();
        expect(first!.queueItemIds, ['gen-1', 'gen-2', 'gen-3']);
        expect(first.startIndex, 2);
        expect(store.value!.queueItemIds, ['gen-1', 'gen-2', 'gen-3']);
        expect(store.value!.currentQueueItemId, 'gen-3');

        final second = await restore();
        final third = await restore();

        expect(minted, 3);
        expect(second!.queueItemIds, first.queueItemIds);
        expect(third!.queueItemIds, first.queueItemIds);
        expect(third.startIndex, 2);
      },
    );

    test('a short id list is completed once and then stable', () async {
      final store = _MemorySessions(
        session(['a', 'b', 'c'], slots: ['s1'], index: 0, current: 's1'),
      );
      var minted = 0;
      final restore = RestorePlaybackSessionUseCase(
        sessions: store,
        tracks: _MemoryTracks(tracks),
        newQueueItemId: () => 'gen-${++minted}',
      );

      final first = await restore();
      final second = await restore();

      expect(first!.queueItemIds, ['s1', 'gen-1', 'gen-2']);
      expect(second!.queueItemIds, ['s1', 'gen-1', 'gen-2']);
      expect(minted, 2);
    });
  });

  group('PlayerBloc queue slots', () {
    late _FakeEngine engine;
    late PlayerBloc bloc;
    var minted = 0;

    Future<PlayerBloc> boot() async {
      engine = _FakeEngine();
      final instance = PlayerBloc(
        analytics: const NoopAnalyticsTracker(),
        service: engine,
        saveListeningSummary: SaveListeningSummaryUseCase(repo: _NoopRecords()),
        checkpoints: _NoopCheckpoints(),
        buildQueue: BuildPlaybackQueueUseCase(),
        restorePlayback: RestorePlaybackSessionUseCase(
          sessions: sessions,
          tracks: _MemoryTracks([_track('a'), _track('b'), _track('c')]),
        ),
        sessions: sessions,
        skipTrack: const SkipTrackUseCase(),
        commands: PlaybackCommandBusImpl(),
        listeningTracker: ListeningTracker.disabled(),
        newQueueItemId: () => 'slot-${++minted}',
      );
      await instance.stream.firstWhere((s) => !s.isRestoring);
      return instance;
    }

    /// Simulates quitting and relaunching the app.
    Future<void> restart() async {
      await bloc.close();
      await engine.close();
      bloc = await boot();
    }

    Future<void> settle() => pumpEventQueue(times: 40);

    setUp(() async {
      minted = 0;
      bloc = await boot();
    });

    tearDown(() async {
      await bloc.close();
      await engine.close();
    });

    Future<void> queue(List<Track> tracks, {Track? start}) async {
      bloc.add(PlayerQueueSet(tracks, startTrack: start, autoPlay: false));
      await settle();
    }

    List<String> ids() => bloc.state.queue.map((t) => t.id).toList();

    test(
      'queue [A, B, A] gets one slot id per entry and survives restart',
      () async {
        await queue([_track('a'), _track('b'), _track('a')]);

        expect(bloc.state.queueItemIds, ['slot-1', 'slot-2', 'slot-3']);
        await restart();

        expect(ids(), ['a', 'b', 'a']);
        expect(bloc.state.queueItemIds, ['slot-1', 'slot-2', 'slot-3']);
      },
    );

    test('the second A stays selected across a restart', () async {
      await queue([_track('a'), _track('b'), _track('a')]);
      bloc.add(PlayerTrackSelected(index: 2));
      await settle();
      expect(bloc.state.currentIndex, 2);
      expect(bloc.state.currentQueueItemId, 'slot-3');

      await restart();

      expect(bloc.state.currentIndex, 2);
      expect(bloc.state.currentQueueItemId, 'slot-3');
      expect(bloc.state.currentTrack?.id, 'a');
      expect(engine.queue.map((t) => t.id), ['a', 'b', 'a']);
      expect(engine.index, 2);
    });

    test('playback position survives a restart', () async {
      await queue([_track('a'), _track('b')]);
      bloc.add(PlayerSeeked(const Duration(seconds: 42)));
      await settle();
      bloc.add(PlayerSessionFlushRequested());
      await settle();

      await restart();

      expect(bloc.state.position, const Duration(seconds: 42));
      expect(engine.initialPosition, const Duration(seconds: 42));
    });

    test('removing the first A leaves the second A and its id', () async {
      await queue([_track('a'), _track('b'), _track('a')]);

      bloc.add(PlayerQueueItemRemoved('slot-1'));
      await settle();

      expect(ids(), ['b', 'a']);
      expect(bloc.state.queueItemIds, ['slot-2', 'slot-3']);
      expect(engine.queue.map((t) => t.id), ['b', 'a']);
      await restart();
      expect(ids(), ['b', 'a']);
      expect(bloc.state.queueItemIds, ['slot-2', 'slot-3']);
    });

    test(
      'removing a slot before the playing one keeps the playing slot',
      () async {
        await queue([_track('a'), _track('b'), _track('a')]);
        bloc.add(PlayerTrackSelected(index: 2));
        await settle();

        bloc.add(PlayerQueueItemRemoved('slot-1'));
        await settle();

        expect(bloc.state.currentQueueItemId, 'slot-3');
        expect(bloc.state.currentIndex, 1);
        expect(engine.index, 1);
      },
    );

    test('removing a track by id still removes every slot of it', () async {
      await queue([_track('a'), _track('b'), _track('a')]);

      bloc.add(PlayerTrackRemoved('a'));
      await settle();

      expect(ids(), ['b']);
      expect(bloc.state.queueItemIds, ['slot-2']);
    });

    test('appending a queued track creates a new slot', () async {
      await queue([_track('a'), _track('b')]);

      bloc.add(PlayerTracksAppended([_track('a')]));
      await settle();

      expect(ids(), ['a', 'b', 'a']);
      expect(bloc.state.queueItemIds, ['slot-1', 'slot-2', 'slot-3']);
      await restart();
      expect(ids(), ['a', 'b', 'a']);
      expect(bloc.state.queueItemIds, ['slot-1', 'slot-2', 'slot-3']);
    });

    test(
      'reordering keeps every slot id and follows the playing slot',
      () async {
        await queue([_track('a'), _track('b'), _track('a')]);

        bloc.add(PlayerQueueItemMoved(from: 2, to: 0));
        await settle();

        expect(ids(), ['a', 'a', 'b']);
        expect(bloc.state.queueItemIds, ['slot-3', 'slot-1', 'slot-2']);
        expect(bloc.state.currentQueueItemId, 'slot-1');
        expect(bloc.state.currentIndex, 1);
        expect(engine.queue.map((t) => t.id), ['a', 'a', 'b']);
        await restart();
        expect(bloc.state.queueItemIds, ['slot-3', 'slot-1', 'slot-2']);
        expect(bloc.state.currentQueueItemId, 'slot-1');
      },
    );

    test('shuffle keeps slot order and ids, and is restored', () async {
      await queue([_track('a'), _track('b'), _track('a')]);

      bloc.add(PlayerShuffleToggled());
      await settle();

      expect(bloc.state.isShuffleEnabled, isTrue);
      expect(bloc.state.queueItemIds, ['slot-1', 'slot-2', 'slot-3']);
      expect(ids(), ['a', 'b', 'a']);
      await restart();
      expect(bloc.state.isShuffleEnabled, isTrue);
      expect(bloc.state.queueItemIds, ['slot-1', 'slot-2', 'slot-3']);
    });

    test('repeat modes cycle and persist exactly as before', () async {
      await queue([_track('a'), _track('b')]);

      bloc.add(PlayerRepeatCycled());
      await settle();
      final first = bloc.state.loopMode;
      bloc.add(PlayerRepeatCycled());
      await settle();

      expect(first, PlaybackLoopMode.all);
      expect(bloc.state.loopMode, PlaybackLoopMode.one);
      await restart();
      expect(bloc.state.loopMode, PlaybackLoopMode.one);
    });

    test(
      'a track already played can be queued again by wave-style appends',
      () async {
        await queue([_track('a'), _track('b')]);
        bloc.add(PlayerTrackSelected(index: 1));
        await settle();

        bloc.add(PlayerTracksAppended([_track('a'), _track('b')]));
        await settle();
        await restart();

        expect(ids(), ['a', 'b', 'a', 'b']);
        expect(bloc.state.queueItemIds.toSet(), hasLength(4));
      },
    );

    test(
      'restarting twice without changes keeps every id and mints none',
      () async {
        await queue([_track('a'), _track('b'), _track('a')]);
        bloc.add(PlayerTrackSelected(index: 2));
        await settle();
        final mintedBefore = minted;

        await restart();
        final afterFirst = bloc.state.queueItemIds;
        await restart();

        expect(minted, mintedBefore);
        expect(afterFirst, ['slot-1', 'slot-2', 'slot-3']);
        expect(bloc.state.queueItemIds, afterFirst);
        expect(bloc.state.currentQueueItemId, 'slot-3');
      },
    );

    test(
      'ids, provenance and the engine queue agree after every change',
      () async {
        void expectConsistent(String step) {
          final state = bloc.state;
          expect(
            state.queueItemIds,
            hasLength(state.queue.length),
            reason: step,
          );
          expect(
            state.queueProvenance,
            hasLength(state.queue.length),
            reason: step,
          );
          expect(
            state.queueItemIds.toSet(),
            hasLength(state.queue.length),
            reason: step,
          );
          expect(
            engine.queue.map((t) => t.id).toList(),
            state.queue.map((t) => t.id).toList(),
            reason: '$step: logical order matches the engine queue',
          );
          if (state.queue.isNotEmpty) {
            expect(
              state.currentTrack,
              state.queue[state.currentIndex],
              reason: step,
            );
            expect(engine.index, state.currentIndex, reason: step);
          }
        }

        await queue([_track('a'), _track('b'), _track('a'), _track('c')]);
        expectConsistent('set queue');
        bloc.add(PlayerShuffleToggled());
        await settle();
        expectConsistent('shuffle on');
        bloc.add(PlayerTracksAppended([_track('b'), _track('a')]));
        await settle();
        expectConsistent('append while shuffled');
        bloc.add(PlayerQueueItemMoved(from: 5, to: 1));
        await settle();
        expectConsistent('move while shuffled');
        bloc.add(PlayerTrackSelected(index: 3));
        await settle();
        expectConsistent('select');
        bloc.add(PlayerQueueItemRemoved(bloc.state.queueItemIds[0]));
        await settle();
        expectConsistent('remove before current');
        bloc.add(PlayerTrackRemoved('b'));
        await settle();
        expectConsistent('remove track everywhere');
        bloc.add(PlayerShuffleToggled());
        await settle();
        expectConsistent('shuffle off');
        await restart();
        expectConsistent('restart');
      },
    );

    test('surviving slots keep their ids through every other change', () async {
      await queue([_track('a'), _track('b'), _track('a'), _track('c')]);
      final original = Map.fromIterables(
        bloc.state.queueItemIds,
        bloc.state.queue.map((t) => t.id),
      );

      bloc.add(PlayerShuffleToggled());
      await settle();
      bloc.add(PlayerQueueItemMoved(from: 0, to: 3));
      await settle();
      bloc.add(PlayerQueueItemRemoved('slot-2'));
      await settle();
      bloc.add(PlayerTracksAppended([_track('a')]));
      await settle();

      for (final entry in original.entries) {
        if (entry.key == 'slot-2') continue;
        final index = bloc.state.queueItemIds.indexOf(entry.key);
        expect(index, isNonNegative, reason: '${entry.key} survived');
        expect(bloc.state.queue[index].id, entry.value);
      }
      expect(bloc.state.queueItemIds, isNot(contains('slot-2')));
      expect(bloc.state.queueItemIds.last, 'slot-5');
    });

    test('replacing the queue mints new slots', () async {
      await queue([_track('a'), _track('b')]);
      await queue([_track('a'), _track('b')]);

      expect(bloc.state.queueItemIds, ['slot-3', 'slot-4']);
    });
  });
}

Track _track(String id) => Track(
  id: id,
  title: id,
  artists: const [Artist(id: 'artist', name: 'Artist')],
  duration: const Duration(minutes: 3),
  source: Source(type: SourceType.localFile, originalUrl: '/$id.mp3'),
  addedAt: DateTime.utc(2026),
  filePath: '$id.mp3',
);

/// Engine stand-in that, like just_audio, owns queue order and the current
/// index, follows the playing source when entries move, and shuffles without
/// reordering.
class _MemorySessions implements PlaybackSessionRepository {
  _MemorySessions(this.value);

  PlaybackSession? value;

  @override
  Future<PlaybackSession?> load() async => value;
  @override
  Future<void> replace(PlaybackSession session) async => value = session;
  @override
  Future<void> updatePlayback(PlaybackSession session) async => value = session;
  @override
  Future<void> clear() async => value = null;
}

class _FakeEngine implements AudioPlayerPort, ReorderableQueuePort {
  final _position = StreamController<Duration>.broadcast();
  final _duration = StreamController<Duration?>.broadcast();
  final _playing = StreamController<bool>.broadcast();
  final _index = StreamController<int?>.broadcast();
  final _processing = StreamController<PlaybackProcessingState>.broadcast();

  List<Track> queue = [];
  int index = 0;
  Duration initialPosition = Duration.zero;
  PlaybackLoopMode loopMode = PlaybackLoopMode.off;
  bool shuffleEnabled = false;

  @override
  Stream<Duration> get positionStream => _position.stream;
  @override
  Stream<Duration?> get durationStream => _duration.stream;
  @override
  Stream<bool> get playingStream => _playing.stream;
  @override
  Stream<int?> get indexStream => _index.stream;
  @override
  Stream<PlaybackProcessingState> get processingStream => _processing.stream;
  @override
  List<int>? get shuffleIndices => shuffleEnabled
      ? List.generate(queue.length, (i) => queue.length - 1 - i)
      : null;

  @override
  Future<void> setQueue(
    List<Track> tracks, {
    int index = 0,
    Duration initialPosition = Duration.zero,
  }) async {
    queue = List.of(tracks);
    this.index = index;
    this.initialPosition = initialPosition;
  }

  @override
  Future<void> appendQueue(List<Track> tracks) async => queue.addAll(tracks);

  @override
  Future<void> removeQueueItemsAt(List<int> indices) async {
    final removedBefore = indices.toSet().where((i) => i < index).length;
    for (final i in indices.toSet().toList()..sort((a, b) => b.compareTo(a))) {
      queue.removeAt(i);
    }
    if (queue.isEmpty) {
      index = 0;
    } else {
      index = (index - removedBefore).clamp(0, queue.length - 1);
    }
    _index.add(index);
  }

  @override
  Future<void> moveQueueItem(int from, int to) async {
    final playing = index;
    queue.insert(to, queue.removeAt(from));
    if (playing == from) {
      index = to;
    } else if (from < playing && to >= playing) {
      index = playing - 1;
    } else if (from > playing && to <= playing) {
      index = playing + 1;
    }
    _index.add(index);
  }

  @override
  Future<void> clearQueue() async => queue = [];
  @override
  Future<void> play() async => _playing.add(true);
  @override
  Future<void> pause() async => _playing.add(false);
  @override
  Future<void> seek(Duration position) async => _position.add(position);
  @override
  Future<void> seekToIndex(int index) async {
    this.index = index;
    _index.add(index);
  }

  @override
  Future<void> skipToNext() async {}
  @override
  Future<void> skipToPrevious() async {}
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> setLoopMode(PlaybackLoopMode mode) async => loopMode = mode;
  @override
  Future<void> setShuffleModeEnabled(bool enabled) async =>
      shuffleEnabled = enabled;
  @override
  Future<void> dispose() async {}

  Future<void> close() async {
    await _position.close();
    await _duration.close();
    await _playing.close();
    await _index.close();
    await _processing.close();
  }
}

class _MemoryTracks implements TrackRepository {
  _MemoryTracks(List<Track> tracks)
    : tracks = {for (final track in tracks) track.id: track};

  final Map<String, Track> tracks;

  @override
  Future<List<Track>> getTracksByIds(List<String> ids) async =>
      ids.map((id) => tracks[id]).whereType<Track>().toList();
  @override
  Future<List<Track>> getTracks() async => tracks.values.toList();
  @override
  Future<Track?> getTrackById(String id) async => tracks[id];
  @override
  Future<List<Track>> searchTracks(
    String query, {
    required int limit,
    required int offset,
  }) async => const [];
  @override
  Future<void> updateMetadata(Track track) async {}
  @override
  Stream<void> watchChanges() => const Stream.empty();
}

class _NoopCheckpoints implements ListeningCheckpointRepository {
  @override
  Future<ListeningCheckpoint?> load() async => null;
  @override
  Future<void> clear(String id) async {}
  @override
  Future<ListeningCheckpoint> save(
    Track track,
    Duration listenedDuration,
  ) async => ListeningCheckpoint(
    id: 'checkpoint',
    trackId: track.id,
    trackTitle: track.title,
    artistName: 'Artist',
    sourceType: track.source.type,
    listenedDuration: listenedDuration,
    updatedAt: DateTime.now(),
  );
}

class _NoopRecords implements ListeningSummaryRepository {
  @override
  Future<void> save(ListeningSummary record) async {}
  @override
  Future<ListeningStatsSummary> aggregate({required DateTime from}) async =>
      const ListeningStatsSummary(
        totalTracks: 0,
        totalTime: Duration.zero,
        uniqueArtists: 0,
        bySource: {},
      );
  @override
  Future<void> clear() async {}
  @override
  Future<List<String>> getRecentTrackIds({int limit = 20}) async => const [];
  @override
  Stream<void> watchChanges() => const Stream.empty();
}
