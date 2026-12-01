import 'package:owlsonic/core/telemetry/analytics_tracker.dart';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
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
import 'package:owlsonic/layers/domain/usecases/build_playback_queue_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/restore_playback_session_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/save_listening_summary_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/skip_track_use_case.dart';
import 'package:owlsonic/layers/domain/services/listening_tracker.dart';
import 'package:owlsonic/core/services/audio_player/playback_command_bus_impl.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';

void main() {
  test(
    'desktop volume control updates the player and clamps its range',
    () async {
      final player = _FakeAudioPlayer();
      final bloc = _bloc(
        player: player,
        sessions: _MemorySessions(null),
        tracks: const [],
      );
      addTearDown(() async {
        await bloc.close();
        await player.close();
      });
      await bloc.stream.firstWhere((state) => !state.isRestoring);

      final quieter = bloc.stream.firstWhere((state) => state.volume == .35);
      bloc.add(PlayerVolumeChanged(.35));
      await quieter;
      expect(player.volume, .35);

      final clamped = bloc.stream.firstWhere((state) => state.volume == 1);
      bloc.add(PlayerVolumeChanged(2));
      await clamped;
      expect(player.volume, 1);
    },
  );

  test(
    'cold restore loads the queue and always leaves playback paused',
    () async {
      final tracks = [_track('a'), _track('b')];
      final sessions = _MemorySessions(
        PlaybackSession(
          queueTrackIds: const ['a', 'b'],
          currentTrackId: 'b',
          currentQueuePosition: 1,
          position: const Duration(seconds: 40),
          shuffleEnabled: true,
          loopMode: PlaybackLoopMode.one,
          updatedAt: DateTime.utc(2026),
        ),
      );
      final player = _FakeAudioPlayer();
      final bloc = _bloc(player: player, sessions: sessions, tracks: tracks);
      addTearDown(() async {
        await bloc.close();
        await player.close();
      });

      final restored = await bloc.stream.firstWhere(
        (state) => !state.isRestoring,
      );

      expect(player.queue.map((track) => track.id), ['a', 'b']);
      expect(player.initialIndex, 1);
      expect(player.initialPosition, const Duration(seconds: 40));
      expect(player.loopMode, PlaybackLoopMode.one);
      expect(player.shuffleEnabled, isTrue);
      expect(player.pauseCalls, 1);
      expect(player.playCalls, 0);
      expect(restored.currentTrack?.id, 'b');
      expect(restored.position, const Duration(seconds: 40));
      expect(restored.isPlaying, isFalse);
    },
  );

  test('a cold start without a snapshot keeps the player empty', () async {
    final sessions = _MemorySessions(null);
    final player = _FakeAudioPlayer();
    final bloc = _bloc(player: player, sessions: sessions, tracks: const []);
    addTearDown(() async {
      await bloc.close();
      await player.close();
    });

    final restored = await bloc.stream.firstWhere(
      (state) => !state.isRestoring,
    );

    expect(restored.queue, isEmpty);
    expect(restored.currentTrack, isNull);
    expect(player.setQueueCalls, 0);
  });

  test('queue and seek changes are flushed to the session store', () async {
    final sessions = _MemorySessions(null);
    final player = _FakeAudioPlayer();
    final track = _track('a');
    final bloc = _bloc(player: player, sessions: sessions, tracks: [track]);
    addTearDown(() async {
      await bloc.close();
      await player.close();
    });
    await bloc.stream.firstWhere((state) => !state.isRestoring);

    bloc.add(PlayerQueueSet([track], autoPlay: false));
    bloc.add(PlayerSeeked(const Duration(seconds: 27)));
    bloc.add(PlayerSessionFlushRequested());
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(sessions.value!.queueTrackIds, ['a']);
    expect(sessions.value!.position, const Duration(seconds: 27));
  });

  test(
    'playback controls stay responsive while play future is pending',
    () async {
      final sessions = _MemorySessions(null);
      final player = _FakeAudioPlayer(holdPlay: true);
      final tracks = [_track('a'), _track('b')];
      final bloc = _bloc(player: player, sessions: sessions, tracks: tracks);
      addTearDown(() async {
        await bloc.close();
        await player.close();
      });
      await bloc.stream.firstWhere((state) => !state.isRestoring);

      final playing = bloc.stream.firstWhere((state) => state.isPlaying);
      bloc.add(PlayerQueueSet(tracks));
      expect((await playing).currentTrack?.id, 'a');

      final switched = bloc.stream.firstWhere(
        (state) => state.currentTrack?.id == 'b',
      );
      bloc.add(PlayerSkippedNext());
      expect((await switched).currentIndex, 1);

      final paused = bloc.stream.firstWhere((state) => !state.isPlaying);
      bloc.add(PlayerPlayPauseToggled());
      await paused;

      expect(player.playCalls, 1);
      expect(player.pauseCalls, 1);
    },
  );

  test('next and previous availability follows the shuffle order', () {
    final tracks = [_track('a'), _track('b')];
    final state = PlayerState(
      queue: tracks,
      currentTrack: tracks[1],
      currentIndex: 1,
      isShuffleEnabled: true,
      shuffleIndices: const [1, 0],
    );

    expect(state.hasPrev, isFalse);
    expect(state.hasNext, isTrue);
  });

  test(
    'removing a non-current track keeps playback on the current one',
    () async {
      final sessions = _MemorySessions(null);
      final player = _FakeAudioPlayer();
      final tracks = [_track('a'), _track('b'), _track('c')];
      final bloc = _bloc(player: player, sessions: sessions, tracks: tracks);
      addTearDown(() async {
        await bloc.close();
        await player.close();
      });
      await bloc.stream.firstWhere((state) => !state.isRestoring);

      bloc.add(PlayerQueueSet(tracks, startTrack: tracks[1], autoPlay: false));
      await bloc.stream.firstWhere((state) => state.currentTrack?.id == 'b');
      bloc.add(PlayerSeeked(const Duration(seconds: 42)));
      await bloc.stream.firstWhere(
        (state) => state.position == const Duration(seconds: 42),
      );

      final removed = Completer<void>();
      bloc.add(PlayerTrackRemoved('a', completer: removed));
      await removed.future;

      expect(player.queue.map((track) => track.id), ['b', 'c']);
      expect(player.initialIndex, 0);
      expect(player.initialPosition, const Duration(seconds: 42));
      expect(bloc.state.currentTrack?.id, 'b');
      expect(bloc.state.position, const Duration(seconds: 42));
    },
  );

  test('removing the current track advances to the next track', () async {
    final sessions = _MemorySessions(null);
    final player = _FakeAudioPlayer();
    final tracks = [_track('a'), _track('b'), _track('c')];
    final bloc = _bloc(player: player, sessions: sessions, tracks: tracks);
    addTearDown(() async {
      await bloc.close();
      await player.close();
    });
    await bloc.stream.firstWhere((state) => !state.isRestoring);

    bloc.add(PlayerQueueSet(tracks, startTrack: tracks[1], autoPlay: false));
    await bloc.stream.firstWhere((state) => state.currentTrack?.id == 'b');

    final removed = Completer<void>();
    bloc.add(PlayerTrackRemoved('b', completer: removed));
    await removed.future;

    expect(player.queue.map((track) => track.id), ['a', 'c']);
    expect(player.initialIndex, 1);
    expect(player.initialPosition, Duration.zero);
    expect(bloc.state.currentTrack?.id, 'c');
    expect(bloc.state.position, Duration.zero);
  });

  test('removing the last current track steps back to previous', () async {
    final sessions = _MemorySessions(null);
    final player = _FakeAudioPlayer();
    final tracks = [_track('a'), _track('b')];
    final bloc = _bloc(player: player, sessions: sessions, tracks: tracks);
    addTearDown(() async {
      await bloc.close();
      await player.close();
    });
    await bloc.stream.firstWhere((state) => !state.isRestoring);

    bloc.add(PlayerQueueSet(tracks, startTrack: tracks[1], autoPlay: false));
    await bloc.stream.firstWhere((state) => state.currentTrack?.id == 'b');

    final removed = Completer<void>();
    bloc.add(PlayerTrackRemoved('b', completer: removed));
    await removed.future;

    expect(player.queue.map((track) => track.id), ['a']);
    expect(player.initialIndex, 0);
    expect(bloc.state.currentTrack?.id, 'a');
  });

  test('removing the only queued track clears playback and session', () async {
    final sessions = _MemorySessions(null);
    final player = _FakeAudioPlayer();
    final track = _track('a');
    final bloc = _bloc(player: player, sessions: sessions, tracks: [track]);
    addTearDown(() async {
      await bloc.close();
      await player.close();
    });
    await bloc.stream.firstWhere((state) => !state.isRestoring);

    bloc.add(PlayerQueueSet([track], autoPlay: false));
    await bloc.stream.firstWhere((state) => state.currentTrack?.id == 'a');

    final removed = Completer<void>();
    bloc.add(PlayerTrackRemoved('a', completer: removed));
    await removed.future;
    bloc.add(PlayerSessionFlushRequested());
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(player.clearQueueCalls, 1);
    expect(bloc.state.queue, isEmpty);
    expect(bloc.state.currentTrack, isNull);
    expect(bloc.state.isPlaying, isFalse);
    expect(sessions.value, isNull);
  });
}

PlayerBloc _bloc({
  required _FakeAudioPlayer player,
  required _MemorySessions sessions,
  required List<Track> tracks,
}) => PlayerBloc(
  analytics: const NoopAnalyticsTracker(),
  service: player,
  saveListeningSummary: SaveListeningSummaryUseCase(repo: _NoopRecords()),
  checkpoints: _NoopCheckpoints(),
  buildQueue: BuildPlaybackQueueUseCase(),
  restorePlayback: RestorePlaybackSessionUseCase(
    sessions: sessions,
    tracks: _MemoryTracks(tracks),
  ),
  sessions: sessions,
  skipTrack: const SkipTrackUseCase(),
  commands: PlaybackCommandBusImpl(),
  listeningTracker: ListeningTracker.disabled(),
);

Track _track(String id) => Track(
  id: id,
  title: id,
  artists: const [Artist(id: 'artist', name: 'Artist')],
  duration: const Duration(minutes: 3),
  source: Source(type: SourceType.localFile, originalUrl: '/$id.mp3'),
  addedAt: DateTime.utc(2026),
  filePath: '$id.mp3',
);

class _FakeAudioPlayer implements AudioPlayerPort {
  _FakeAudioPlayer({this.holdPlay = false});

  final bool holdPlay;
  final _position = StreamController<Duration>.broadcast();
  final _duration = StreamController<Duration?>.broadcast();
  final _playing = StreamController<bool>.broadcast();
  final _index = StreamController<int?>.broadcast();
  final _processing = StreamController<PlaybackProcessingState>.broadcast();

  List<Track> queue = const [];
  int initialIndex = 0;
  Duration initialPosition = Duration.zero;
  PlaybackLoopMode loopMode = PlaybackLoopMode.off;
  bool shuffleEnabled = false;
  double volume = 1;
  int pauseCalls = 0;
  int playCalls = 0;
  int setQueueCalls = 0;
  int clearQueueCalls = 0;
  Completer<void>? _playCompleter;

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
  List<int>? get shuffleIndices => shuffleEnabled ? [1, 0] : null;

  @override
  Future<void> setQueue(
    List<Track> tracks, {
    int index = 0,
    Duration initialPosition = Duration.zero,
  }) async {
    setQueueCalls++;
    queue = tracks;
    initialIndex = index;
    this.initialPosition = initialPosition;
  }

  @override
  Future<void> appendQueue(List<Track> tracks) async {
    queue = [...queue, ...tracks];
  }

  @override
  Future<void> removeQueueItemsAt(List<int> indices) async {
    final unique = indices.toSet();
    final removedBefore = unique.where((i) => i < initialIndex).length;
    final descending = unique.toList()
      ..sort((left, right) => right.compareTo(left));
    for (final index in descending) {
      if (index >= 0 && index < queue.length) queue.removeAt(index);
    }
    if (queue.isEmpty) {
      initialIndex = 0;
    } else {
      initialIndex = (initialIndex - removedBefore).clamp(0, queue.length - 1);
    }
    _index.add(initialIndex);
  }

  @override
  Future<void> clearQueue() async {
    clearQueueCalls++;
    queue = const [];
    initialIndex = 0;
    initialPosition = Duration.zero;
    _playing.add(false);
  }

  @override
  Future<void> pause() async {
    pauseCalls++;
    _playing.add(false);
    final completer = _playCompleter;
    if (completer != null && !completer.isCompleted) completer.complete();
  }

  @override
  Future<void> play() {
    playCalls++;
    _playing.add(true);
    if (!holdPlay) return Future.value();
    _playCompleter = Completer<void>();
    return _playCompleter!.future;
  }

  @override
  Future<void> seek(Duration position) async {
    initialPosition = position;
    _position.add(position);
  }

  @override
  Future<void> seekToIndex(int index) async {
    initialIndex = index;
    _index.add(index);
  }

  @override
  Future<void> skipToNext() async {
    if (initialIndex >= queue.length - 1) return;
    initialIndex++;
    _index.add(initialIndex);
  }

  @override
  Future<void> skipToPrevious() async {
    if (initialIndex <= 0) return;
    initialIndex--;
    _index.add(initialIndex);
  }

  @override
  Future<void> setLoopMode(PlaybackLoopMode mode) async => loopMode = mode;

  @override
  Future<void> setVolume(double volume) async => this.volume = volume;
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
