import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/recommendation/unsaved_wave_source.dart';
import 'package:owlsonic/core/services/recommendation/wave_mix.dart';
import 'package:owlsonic/core/services/recommendation/wave_recommendation_config.dart';
import 'package:owlsonic/core/services/recommendation/wave_recommendation_engine.dart';
import 'package:owlsonic/core/telemetry/analytics_tracker.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/repositories/cloud_local_store.dart';
import 'package:owlsonic/layers/domain/entities/artist.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_models.dart';
import 'package:owlsonic/layers/domain/entities/listening_event.dart';
import 'package:owlsonic/layers/domain/entities/listening_summary.dart';
import 'package:owlsonic/layers/domain/entities/mood_wave.dart';
import 'package:owlsonic/layers/domain/entities/playback_session.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/wave_session.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';
import 'package:owlsonic/layers/domain/repositories/listening_checkpoint_repository.dart';
import 'package:owlsonic/layers/domain/repositories/listening_event_repository.dart';
import 'package:owlsonic/layers/domain/repositories/listening_summary_repository.dart';
import 'package:owlsonic/layers/domain/repositories/playback_command_bus.dart';
import 'package:owlsonic/layers/domain/repositories/playback_session_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:owlsonic/layers/domain/services/listening_tracker.dart';
import 'package:owlsonic/layers/domain/services/wave_scope.dart';
import 'package:owlsonic/layers/domain/usecases/build_playback_queue_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/restore_playback_session_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/save_listening_event_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/save_listening_summary_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/skip_track_use_case.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';

class _NoopPlayerPort extends Fake implements AudioPlayerPort {
  List<Track> queue = const [];
  int currentIndex = 0;

  @override
  Stream<Duration> get positionStream => const Stream.empty();
  @override
  Stream<Duration?> get durationStream => const Stream.empty();
  @override
  Stream<bool> get playingStream => const Stream.empty();
  @override
  Stream<int?> get indexStream => const Stream.empty();
  @override
  Stream<PlaybackProcessingState> get processingStream => const Stream.empty();
  @override
  List<int>? get shuffleIndices => null;

  @override
  Future<void> setQueue(
    List<Track> tracks, {
    int index = 0,
    Duration initialPosition = Duration.zero,
  }) async {
    queue = List<Track>.from(tracks);
    currentIndex = index;
  }

  @override
  Future<void> appendQueue(List<Track> tracks) async {
    queue = [...queue, ...tracks];
  }

  @override
  Future<void> removeQueueItemsAt(List<int> indices) async {
    for (final i in indices.toSet().toList()..sort((a, b) => b.compareTo(a))) {
      queue.removeAt(i);
    }
  }

  @override
  Future<void> play() async {}
  @override
  Future<void> pause() async {}
  @override
  Future<void> clearQueue() async => queue = const [];
  @override
  Future<void> setLoopMode(PlaybackLoopMode mode) async {}
}

class _NoopCommandBus extends Fake implements PlaybackCommandBus {
  @override
  Stream<PlaybackCommand> get commands => const Stream.empty();
}

class _NoopCheckpoints extends Fake implements ListeningCheckpointRepository {
  @override
  Future<ListeningCheckpoint> save(Track track, Duration listened) async =>
      ListeningCheckpoint(
        id: 'cp-1',
        trackId: track.id,
        trackTitle: track.title,
        artistName: track.artists.firstOrNull?.name ?? '',
        sourceType: track.source.type,
        listenedDuration: listened,
        updatedAt: DateTime.utc(2026),
      );
  @override
  Future<void> clear(String id) async {}
}

class _NoopSummaries extends Fake implements ListeningSummaryRepository {
  @override
  Future<void> save(summary) async {}
}

class _NoopEvents extends Fake implements ListeningEventRepository {
  @override
  Future<void> save(ListeningEvent event) async {}
}

class _NoopSessions extends Fake implements PlaybackSessionRepository {
  @override
  Future<PlaybackSession?> load() async => null;
  @override
  Future<void> replace(PlaybackSession snapshot) async {}
  @override
  Future<void> clear() async {}
  @override
  Future<void> updatePlayback(PlaybackSession snapshot) async {}
}

class _NoopTracks extends Fake implements TrackRepository {
  @override
  Future<List<Track>> getTracksByIds(List<String> ids) async => const [];
}

class _FakeWaveEngine extends Fake implements WaveRecommendationEngine {
  _FakeWaveEngine(this.tracks);
  final List<Track> tracks;

  @override
  WaveContinuationConfig get continuationConfig =>
      const WaveContinuationConfig();

  @override
  Future<WaveRecommendationBatch> generate({
    required WaveSession session,
    String? currentTrackId,
    Set<String> queuedTrackIds = const {},
  }) async {
    final excluded = <String>{...queuedTrackIds, ?currentTrackId};
    final eligible = tracks.where((t) => !excluded.contains(t.id)).toList();
    return WaveRecommendationBatch(
      session: session,
      candidates: [
        for (final t in eligible)
          WaveCandidate(track: t, finalScore: 0.9, availableWeight: 1.0),
      ],
    );
  }
}

class _FakeUnsavedWaveSource implements UnsavedWaveSource {
  _FakeUnsavedWaveSource(this.items);
  final List<SharedPlayable> items;

  @override
  bool get isAvailable => true;

  @override
  Future<List<UnsavedWaveCandidate>> take(
    int count, {
    required WaveSession session,
    required Set<String> exclude,
  }) async => [
    for (final item in items)
      if (!exclude.contains(item.ref.storageKey))
        UnsavedWaveCandidate(track: item.toTrack(), similarity: 0.9),
  ].take(count).toList();
}

Track _track(String id, String title) => Track(
  id: id,
  title: title,
  artists: [Artist(id: 'ar-$id', name: 'Artist $id')],
  duration: const Duration(minutes: 3),
  source: const Source(
    type: SourceType.localFile,
    originalUrl: '/music/song.mp3',
    isAvailable: true,
  ),
  addedAt: DateTime.utc(2026, 1, 1),
  filePath: '/music/$id.mp3',
);

void main() {
  group('CloudLocalStore.adoptMigratedTrack re-keying', () {
    test(
      'preserves ingestion jobs, lyrics, and personal mood adjustments',
      () async {
        final db = AppDatabase(NativeDatabase.memory());
        addTearDown(db.close);
        final store = CloudLocalStore(db);
        final now = DateTime.utc(2026, 5, 1);

        await db
            .into(db.trackTable)
            .insert(
              TrackTableCompanion.insert(
                id: 'local-1',
                title: 'Local Track',
                durationMs: const Value(180000),
                sourceType: 'youtube',
                sourceUri: 'https://youtu.be/abc12345678',
                addedAt: Value(now),
                pathToFile: const Value('/music/local-1.mp3'),
              ),
            );
        await db
            .into(db.audioIngestionJobTable)
            .insert(
              AudioIngestionJobTableCompanion.insert(
                id: 'job-1',
                ownerKey: 'acc-1',
                trackId: 'local-1',
                filePath: '/music/local-1.mp3',
                claimProvider: const Value('youtube'),
                claimProviderTrackId: const Value('abc12345678'),
                idempotencyKey: 'idem-1',
                state: 'queued',
                createdAt: now,
                updatedAt: now,
              ),
            );
        await db
            .into(db.trackLyricsTable)
            .insert(
              TrackLyricsTableCompanion.insert(
                trackId: 'local-1',
                source: 'lrclib',
                plainText: 'Hello world',
                contentHash: 'b' * 64,
                fetchedAt: now,
                updatedAt: now,
              ),
            );
        await db
            .into(db.lyricsResolutionStateTable)
            .insert(
              LyricsResolutionStateTableCompanion.insert(
                trackId: 'local-1',
                status: 'found',
                updatedAt: now,
              ),
            );
        await db
            .into(db.personalMoodAdjustmentTable)
            .insert(
              PersonalMoodAdjustmentTableCompanion.insert(
                trackId: 'local-1',
                valence: 0.4,
                arousal: -0.2,
                updatedAt: now,
              ),
            );

        final rekeyed = <({String oldId, String newId})>[];
        final sub = store.rekeyedTracks.listen(rekeyed.add);
        addTearDown(sub.cancel);

        final cloudTrack = CloudTrack(
          id: 'cloud-99',
          title: 'Local Track',
          artistName: null,
          albumTitle: null,
          duration: const Duration(minutes: 3),
          hasArtwork: false,
          addedAt: now,
        );

        await store.adoptMigratedTrack(
          localTrackId: 'local-1',
          uploaded: cloudTrack,
        );
        await pumpEventQueue();

        final jobs = await db.select(db.audioIngestionJobTable).get();
        expect(jobs.single.trackId, 'cloud-99');

        final lyrics = await db.select(db.trackLyricsTable).get();
        expect(lyrics.single.trackId, 'cloud-99');

        final resState = await db.select(db.lyricsResolutionStateTable).get();
        expect(resState.single.trackId, 'cloud-99');

        final moodAdj = await db.select(db.personalMoodAdjustmentTable).get();
        expect(moodAdj.single.trackId, 'cloud-99');

        expect(rekeyed, [(oldId: 'local-1', newId: 'cloud-99')]);
      },
    );
  });

  group('PlayerBloc immediate active Wave mode switch', () {
    test(
      'changing waveMixModeListenable replaces upcoming Wave tracks immediately',
      () async {
        final mode = ValueNotifier<WaveMixMode>(WaveMixMode.myLibrary);
        addTearDown(mode.dispose);
        final player = _NoopPlayerPort();
        final libTracks = [
          _track('l1', 'Lib 1'),
          _track('l2', 'Lib 2'),
          _track('l3', 'Lib 3'),
        ];
        final sharedItems = [
          const SharedPlayable.asset(assetId: 's1', title: 'Discover 1'),
          const SharedPlayable.asset(assetId: 's2', title: 'Discover 2'),
          const SharedPlayable.asset(assetId: 's3', title: 'Discover 3'),
        ];
        final waveEngine = _FakeWaveEngine(libTracks);
        final sessions = _NoopSessions();
        final bloc = PlayerBloc(
          service: player,
          saveListeningSummary: SaveListeningSummaryUseCase(
            repo: _NoopSummaries(),
          ),
          checkpoints: _NoopCheckpoints(),
          buildQueue: BuildPlaybackQueueUseCase(),
          restorePlayback: RestorePlaybackSessionUseCase(
            sessions: sessions,
            tracks: _NoopTracks(),
          ),
          sessions: sessions,
          skipTrack: const SkipTrackUseCase(),
          commands: _NoopCommandBus(),
          listeningTracker: ListeningTracker(
            saveEvent: SaveListeningEventUseCase(_NoopEvents()),
          ),
          analytics: const NoopAnalyticsTracker(),
          waveRecommendationEngine: waveEngine,
          unsavedWaveSource: _FakeUnsavedWaveSource(sharedItems),
          waveMixModeListenable: mode,
          waveScope: WaveScope(),
        );
        addTearDown(bloc.close);

        await bloc.stream.firstWhere((s) => !s.isRestoring);

        bloc.add(
          PlayerMoodWaveStarted(
            targetValence: 0.2,
            targetArousal: 0.1,
            radius: 0.4,
            mode: MoodWaveMode.stay,
            autoPlay: false,
          ),
        );
        final initialWave = await bloc.stream.firstWhere(
          (s) => s.waveSession != null && s.queue.length >= 2,
        );
        final playingBefore = initialWave.currentTrack!.id;
        expect(
          initialWave.queue.every((t) => !t.isSharedPlayable),
          isTrue,
          reason: 'My Library mode queues only library tracks',
        );

        // Switch to Discover while Wave is active: upcoming queue must immediately
        // regenerate to include shared discover tracks while keeping current track.
        mode.value = WaveMixMode.discover;
        final updatedWave = await bloc.stream.firstWhere(
          (s) => s.queue.any((t) => t.isSharedPlayable),
        );
        expect(updatedWave.currentTrack!.id, playingBefore);
        expect(
          updatedWave.queue.skip(1).any((t) => t.isSharedPlayable),
          isTrue,
        );
      },
    );
  });
}
