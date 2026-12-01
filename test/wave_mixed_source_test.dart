import 'package:owlsonic/core/telemetry/analytics_tracker.dart';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/audio_player/playback_command_bus_impl.dart';
import 'package:owlsonic/core/services/music_analysis/music_analysis_model_registry.dart';
import 'package:owlsonic/core/services/recommendation/mood_wave_config.dart';
import 'package:owlsonic/core/services/recommendation/mood_wave_engine.dart';
import 'package:owlsonic/layers/domain/entities/artist.dart';
import 'package:owlsonic/layers/domain/entities/listening_summary.dart';
import 'package:owlsonic/layers/domain/entities/mood_map.dart';
import 'package:owlsonic/layers/domain/entities/mood_wave.dart';
import 'package:owlsonic/layers/domain/entities/music_analysis.dart';
import 'package:owlsonic/layers/domain/entities/playback_session.dart';
import 'package:owlsonic/layers/domain/entities/queue_entry_provenance.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_embedding.dart';
import 'package:owlsonic/layers/domain/entities/track_emotion_analysis.dart';
import 'package:owlsonic/layers/domain/entities/track_temporal_embedding.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';
import 'package:owlsonic/layers/domain/repositories/listening_checkpoint_repository.dart';
import 'package:owlsonic/layers/domain/repositories/listening_summary_repository.dart';
import 'package:owlsonic/layers/domain/repositories/mood_map_repository.dart';
import 'package:owlsonic/layers/domain/repositories/playback_session_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_embedding_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_temporal_embedding_repository.dart';
import 'package:owlsonic/layers/domain/services/listening_tracker.dart';
import 'package:owlsonic/layers/domain/usecases/build_playback_queue_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/restore_playback_session_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/save_listening_summary_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/skip_track_use_case.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';

import 'package:owlsonic/core/services/recommendation/unsaved_wave_source.dart';
import 'package:owlsonic/core/services/recommendation/wave_mix.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/entities/wave_session.dart';

// Mixed-source Wave: saved tracks and unsaved (provider-identity) candidates
// are combined by the orchestrator BEFORE the queue is built.

class _FakeUnsaved implements UnsavedWaveSource {
  _FakeUnsaved(this.pool);
  final List<Track> pool;
  bool available = true;
  final calls = <Set<String>>[];

  @override
  bool get isAvailable => available;

  @override
  Future<List<UnsavedWaveCandidate>> take(
    int count, {
    required WaveSession session,
    required Set<String> exclude,
  }) async {
    calls.add(exclude);
    final fresh = pool
        .where((t) => !exclude.contains(t.id))
        .take(count)
        .toList();
    return [for (final t in fresh) UnsavedWaveCandidate(track: t)];
  }
}

Track _virtual(int n) => SharedPlayable(
  provider: 'youtube',
  providerTrackId: 'v$n',
  title: 'v$n',
).toTrack();

class _Mixed {
  _Mixed(this.bloc, this.player, this.sessions, this.unsaved);
  final PlayerBloc bloc;
  final _FakeAudioPlayer player;
  final _MemorySessions sessions;
  final _FakeUnsaved unsaved;

  static Future<_Mixed> create({
    required int saved,
    required int fresh,
    required WaveMixMode Function() mode,
  }) async {
    final player = _FakeAudioPlayer();
    final moods = _MoodMapMemory(
      List.generate(saved, (i) => _moodTrack('track-$i', i)),
    );
    final sessions = _MemorySessions();
    final unsaved = _FakeUnsaved([for (var i = 0; i < fresh; i++) _virtual(i)]);
    final bloc = PlayerBloc(
      analytics: const NoopAnalyticsTracker(),
      service: player,
      saveListeningSummary: SaveListeningSummaryUseCase(
        repo: _NoopListeningSummaries(),
      ),
      checkpoints: _NoopCheckpoints(),
      buildQueue: BuildPlaybackQueueUseCase(),
      restorePlayback: RestorePlaybackSessionUseCase(
        sessions: sessions,
        tracks: _EmptyTracks(),
      ),
      sessions: sessions,
      skipTrack: const SkipTrackUseCase(),
      commands: PlaybackCommandBusImpl(),
      listeningTracker: ListeningTracker.disabled(),
      moodWaveEngine: MoodWaveEngine(
        moods: moods,
        globalEmbeddings: _EmptyGlobalEmbeddings(),
        temporalEmbeddings: _EmptyTemporalEmbeddings(),
        registry: MusicAnalysisModelRegistry(
          models: _EmptyAnalysisClient().models,
        ),
        config: const MoodWaveConfig(),
      ),
      unsavedWaveSource: unsaved,
      waveMixMode: mode,
    );
    await _until(() => !bloc.state.isRestoring);
    return _Mixed(bloc, player, sessions, unsaved);
  }

  void start() => bloc.add(
    PlayerMoodWaveStarted(
      targetValence: 0,
      targetArousal: 0,
      radius: 0.5,
      mode: MoodWaveMode.stay,
      autoPlay: false,
    ),
  );

  Future<void> close() async {
    await bloc.close();
    await player.close();
  }
}

bool _isUnsaved(Track t) => t.id.startsWith('provider:');

void main() {
  test(
    'BALANCED: the first batch alternates saved and unsaved, before the queue exists',
    () async {
      final h = await _Mixed.create(
        saved: 12,
        fresh: 6,
        mode: () => WaveMixMode.balanced,
      );
      addTearDown(h.close);
      h.start();
      await _until(() => h.bloc.state.queue.length == 5);

      final queue = h.bloc.state.queue;
      expect(queue.map(_isUnsaved).toList(), [false, true, false, true, false]);
      expect(
        h.player.queue.map((t) => t.id),
        queue.map((t) => t.id),
        reason: 'the engine got exactly the finished batch',
      );
      expect(
        h.bloc.state.queueItemIds.toSet(),
        hasLength(5),
        reason: 'one stable slot id each',
      );
      expect(
        h.bloc.state.queueProvenance,
        everyElement(
          isA<QueueEntryProvenance>().having(
            (p) => p.waveSessionId,
            'wave',
            h.bloc.state.waveSession!.id,
          ),
        ),
      );
    },
  );

  test(
    'later batches never repeat an unsaved item and keep one Wave session',
    () async {
      final h = await _Mixed.create(
        saved: 20,
        fresh: 10,
        mode: () => WaveMixMode.balanced,
      );
      addTearDown(h.close);
      h.start();
      await _until(() => h.bloc.state.queue.length == 5);
      final session = h.bloc.state.waveSession!.id;
      final firstBatch = h.bloc.state.queue.map((t) => t.id).toList();

      h.player.index.add(2); // 3 tracks left -> next batch
      await _until(() => h.player.appendCalls == 1);

      final ids = h.bloc.state.queue.map((t) => t.id).toList();
      expect(ids.toSet(), hasLength(ids.length));
      expect(h.bloc.state.waveSession!.id, session);
      expect(
        h.unsaved.calls.last,
        containsAll(firstBatch.where((id) => id.startsWith('provider:'))),
        reason: 'what is already queued is excluded from the next draw',
      );
    },
  );

  test(
    'DISCOVER: only unsaved items, and an empty draw is NOT filled with saved tracks',
    () async {
      final h = await _Mixed.create(
        saved: 12,
        fresh: 3,
        mode: () => WaveMixMode.discover,
      );
      addTearDown(h.close);
      h.start();
      await _until(() => h.bloc.state.queue.isNotEmpty);
      expect(h.bloc.state.queue.every(_isUnsaved), isTrue);
      expect(h.bloc.state.queue, hasLength(3));

      final empty = await _Mixed.create(
        saved: 12,
        fresh: 0,
        mode: () => WaveMixMode.discover,
      );
      addTearDown(empty.close);
      empty.start();
      await _until(() => empty.bloc.state.isWaveWaiting);
      expect(
        empty.bloc.state.queue,
        isEmpty,
        reason: 'saved items are not slipped into DISCOVER',
      );
    },
  );

  test('MY LIBRARY never asks for unsaved music', () async {
    final h = await _Mixed.create(
      saved: 12,
      fresh: 6,
      mode: () => WaveMixMode.myLibrary,
    );
    addTearDown(h.close);
    h.start();
    await _until(() => h.bloc.state.queue.length == 5);
    expect(h.bloc.state.queue.any(_isUnsaved), isFalse);
    expect(h.unsaved.calls, isEmpty);
  });

  test(
    'an unavailable unsaved source leaves the Wave exactly as before, whatever the mode',
    () async {
      final h = await _Mixed.create(
        saved: 12,
        fresh: 6,
        mode: () => WaveMixMode.discover,
      );
      addTearDown(h.close);
      h.unsaved.available = false;
      h.start();
      await _until(() => h.bloc.state.queue.length == 5);
      expect(h.bloc.state.queue.any(_isUnsaved), isFalse);
      expect(h.unsaved.calls, isEmpty);
    },
  );

  test('BALANCED with nothing unsaved plays the saved half only', () async {
    final h = await _Mixed.create(
      saved: 12,
      fresh: 0,
      mode: () => WaveMixMode.balanced,
    );
    addTearDown(h.close);
    h.start();
    await _until(() => h.bloc.state.queue.length == 5);
    expect(h.bloc.state.queue.any(_isUnsaved), isFalse);
  });

  test(
    'the saved session keeps provider slots, their ids and the Wave owner link',
    () async {
      final h = await _Mixed.create(
        saved: 12,
        fresh: 6,
        mode: () => WaveMixMode.balanced,
      );
      addTearDown(h.close);
      h.start();
      await _until(() => h.bloc.state.queue.length == 5);
      await h.bloc.stream
          .firstWhere((_) => true)
          .timeout(
            const Duration(milliseconds: 50),
            onTimeout: () => h.bloc.state,
          );
      await _until(
        () =>
            h.sessions.value != null &&
            h.sessions.value!.queueTrackIds.length == 5,
      );

      final saved = h.sessions.value!;
      expect(
        saved.queueTrackIds.where((id) => id.startsWith('provider:')),
        hasLength(2),
      );
      expect(saved.queueItemIds, h.bloc.state.queueItemIds);
    },
  );

  group('orchestrator mix details', () {
    test(
      'tracks the mix left out stay eligible (not marked as generated)',
      () async {
        final h = await _Mixed.create(
          saved: 12,
          fresh: 6,
          mode: () => WaveMixMode.balanced,
        );
        addTearDown(h.close);
        h.start();
        await _until(() => h.bloc.state.queue.length == 5);
        final cycle = h.bloc.state.waveSession!.cycleTrackIds;
        final queued = h.bloc.state.queue.map((t) => t.id).toSet();
        expect(
          cycle,
          queued,
          reason: 'only what was actually queued counts as generated',
        );
      },
    );
  });
}

Future<void> _until(bool Function() condition) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('Condition was not reached');
}

Track _track(String id) => Track(
  id: id,
  title: id,
  artists: const [Artist(id: 'artist', name: 'Artist')],
  duration: const Duration(minutes: 3),
  source: Source(type: SourceType.localFile, originalUrl: '/music/$id.mp3'),
  addedAt: DateTime.utc(2026),
  filePath: '$id.mp3',
);

MoodMapTrack _moodTrack(String id, int index) => MoodMapTrack(
  track: _track(id),
  modelAnalysis: TrackEmotionAnalysis(
    id: 'emotion-$id',
    trackId: id,
    representation: MusicAnalysisRepresentation.audioEmotionGlobal.apiName,
    modelId: 'emotion',
    modelVersion: '1',
    preprocessingVersion: '1',
    contentRevision: 'audio:0',
    audioRevision: 0,
    valence: index * 0.01,
    arousal: index * 0.01,
    moodDistribution: MoodDistribution(const {'calm': 1}),
    analyzedAt: DateTime.utc(2026),
  ),
);

class _MoodMapMemory implements MoodMapRepository {
  _MoodMapMemory(this.tracks);

  final List<MoodMapTrack> tracks;
  int loadCalls = 0;
  int? holdCall;
  Completer<void>? hold;

  @override
  Future<List<MoodMapTrack>> loadTracks() async {
    loadCalls++;
    if (loadCalls == holdCall) await hold?.future;
    return tracks;
  }

  @override
  Future<void> resetPersonalPosition(String trackId) async {}
  @override
  Future<void> savePersonalPosition(PersonalMoodAdjustment adjustment) async {}
  @override
  Stream<void> watchChanges() => const Stream.empty();
}

class _FakeAudioPlayer implements AudioPlayerPort {
  final position = StreamController<Duration>.broadcast();
  final duration = StreamController<Duration?>.broadcast();
  final playing = StreamController<bool>.broadcast();
  final index = StreamController<int?>.broadcast();
  final processing = StreamController<PlaybackProcessingState>.broadcast();
  List<Track> queue = [];
  List<Track> appended = [];
  int appendCalls = 0;
  int playCalls = 0;
  PlaybackLoopMode loopMode = PlaybackLoopMode.off;
  List<int>? nextShuffleIndices;

  @override
  Stream<Duration> get positionStream => position.stream;
  @override
  Stream<Duration?> get durationStream => duration.stream;
  @override
  Stream<int?> get indexStream => index.stream;
  @override
  Stream<bool> get playingStream => playing.stream;
  @override
  Stream<PlaybackProcessingState> get processingStream => processing.stream;
  @override
  List<int>? get shuffleIndices => nextShuffleIndices;

  @override
  Future<void> appendQueue(List<Track> tracks) async {
    appendCalls++;
    appended.addAll(tracks);
    queue.addAll(tracks);
  }

  @override
  Future<void> removeQueueItemsAt(List<int> indices) async {
    final descending = indices.toSet().toList()
      ..sort((left, right) => right.compareTo(left));
    for (final index in descending) {
      if (index >= 0 && index < queue.length) queue.removeAt(index);
    }
    nextShuffleIndices = null;
  }

  @override
  Future<void> clearQueue() async => queue.clear();
  @override
  Future<void> dispose() async {}
  @override
  Future<void> pause() async => playing.add(false);
  @override
  Future<void> play() async {
    playCalls++;
    playing.add(true);
  }

  @override
  Future<void> seek(Duration value) async => position.add(value);
  @override
  Future<void> seekToIndex(int value) async => index.add(value);
  @override
  Future<void> setLoopMode(PlaybackLoopMode mode) async => loopMode = mode;

  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> setQueue(
    List<Track> tracks, {
    int index = 0,
    Duration initialPosition = Duration.zero,
  }) async => queue = List.of(tracks);
  @override
  Future<void> setShuffleModeEnabled(bool enabled) async {}
  @override
  Future<void> skipToNext() async {}
  @override
  Future<void> skipToPrevious() async {}

  Future<void> close() async {
    await position.close();
    await duration.close();
    await playing.close();
    await index.close();
    await processing.close();
  }
}

class _EmptyGlobalEmbeddings implements TrackEmbeddingRepository {
  @override
  Future<void> deleteForTrack(String trackId) async {}
  @override
  Future<TrackEmbedding?> get({
    required String trackId,
    required TrackEmbeddingModality modality,
    required String modelId,
    required String modelVersion,
    required TrackEmbeddingProvider provider,
    String preprocessingVersion = TrackEmbedding.legacyPreprocessingVersion,
    String? contentRevision,
  }) async => null;
  @override
  Future<List<TrackEmbedding>> getBySpace({
    required TrackEmbeddingModality modality,
    required String modelId,
    required String modelVersion,
    required String preprocessingVersion,
    required TrackEmbeddingProvider provider,
  }) async => const [];
  @override
  Future<List<TrackEmbedding>> getForTrack(String trackId) async => const [];
  @override
  Future<void> save(TrackEmbedding embedding) async {}
}

class _EmptyTemporalEmbeddings implements TrackTemporalEmbeddingRepository {
  @override
  Future<TrackTemporalEmbedding?> get({
    required String trackId,
    required String representation,
    required String modelId,
    required String modelVersion,
    required String preprocessingVersion,
    required TrackEmbeddingProvider provider,
    required int audioRevision,
  }) async => null;
  @override
  Future<List<TrackTemporalEmbedding>> getBySpace({
    required String representation,
    required String modelId,
    required String modelVersion,
    required String preprocessingVersion,
    required TrackEmbeddingProvider provider,
  }) async => const [];
  @override
  Future<bool> save(TrackTemporalEmbedding embedding) async => true;
}

class _EmptyAnalysisClient {
  MusicAnalysisModels get models =>
      const MusicAnalysisModels(schemaVersion: '1', models: []);
}

class _NoopListeningSummaries implements ListeningSummaryRepository {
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
  Future<void> save(ListeningSummary record) async {}
  @override
  Stream<void> watchChanges() => const Stream.empty();
}

class _NoopCheckpoints implements ListeningCheckpointRepository {
  @override
  Future<void> clear(String id) async {}
  @override
  Future<ListeningCheckpoint?> load() async => null;
  @override
  Future<ListeningCheckpoint> save(Track track, Duration listenedDuration) =>
      throw UnimplementedError();
}

class _MemorySessions implements PlaybackSessionRepository {
  PlaybackSession? value;
  @override
  Future<void> clear() async => value = null;
  @override
  Future<PlaybackSession?> load() async => value;
  @override
  Future<void> replace(PlaybackSession session) async => value = session;
  @override
  Future<void> updatePlayback(PlaybackSession session) async => value = session;
}

class _EmptyTracks implements TrackRepository {
  @override
  Future<List<Track>> getTracks() async => const [];
  @override
  Future<Track?> getTrackById(String id) async => null;
  @override
  Future<List<Track>> getTracksByIds(List<String> ids) async => const [];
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
