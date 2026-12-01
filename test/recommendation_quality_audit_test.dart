import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/music_analysis/music_analysis_model_registry.dart';
import 'package:owlsonic/core/services/recommendation/artist_wave_config.dart';
import 'package:owlsonic/core/services/recommendation/artist_wave_engine.dart';
import 'package:owlsonic/core/services/recommendation/mood_wave_config.dart';
import 'package:owlsonic/core/services/recommendation/mood_wave_engine.dart';
import 'package:owlsonic/core/services/recommendation/track_wave_config.dart';
import 'package:owlsonic/core/services/recommendation/track_wave_engine.dart';
import 'package:owlsonic/core/services/recommendation/wave_orchestrator.dart';
import 'package:owlsonic/core/services/recommendation/wave_recommendation_engine.dart';
import 'package:owlsonic/layers/domain/entities/mood_map.dart';
import 'package:owlsonic/layers/domain/entities/mood_wave.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_emotion_analysis.dart';
import 'package:owlsonic/layers/domain/entities/track_like_level.dart';
import 'package:owlsonic/layers/domain/entities/wave_session.dart';
import 'package:owlsonic/layers/domain/repositories/mood_map_repository.dart';

import 'support/wave_engine_fakes.dart';

class _MemoryMoods implements MoodMapRepository {
  const _MemoryMoods(this.tracks);
  final List<MoodMapTrack> tracks;

  @override
  Future<List<MoodMapTrack>> loadTracks() async => tracks;

  @override
  Stream<void> watchChanges() => const Stream.empty();

  @override
  Future<void> savePersonalPosition(PersonalMoodAdjustment adjustment) async {}

  @override
  Future<void> resetPersonalPosition(String trackId) async {}
}

MoodMapTrack _moodEntry(
  Track track, {
  required double valence,
  required double arousal,
}) => MoodMapTrack(
  track: track,
  modelAnalysis: TrackEmotionAnalysis(
    id: 'emo-${track.id}',
    trackId: track.id,
    representation: 'audio_emotion',
    modelId: 'emotion-model',
    modelVersion: '1',
    preprocessingVersion: 'prep',
    contentRevision: 'audio:${track.audioRevision}',
    audioRevision: track.audioRevision,
    valence: valence,
    arousal: arousal,
    moodDistribution: null,
    analyzedAt: DateTime.utc(2026),
  ),
);

MusicAnalysisModelRegistry _registry() =>
    MusicAnalysisModelRegistry(models: const WaveModels().models);

void main() {
  group('Recommendation quality audit', () {
    test(
      'MoodWaveEngine avoids stacking the same artist consecutively when alternatives exist',
      () async {
        final tracks = [
          for (var i = 0; i < 4; i++)
            _moodEntry(
              waveTrack('frank-$i', artistId: 'frank-ocean'),
              valence: 0.2 + i * 0.01,
              arousal: -0.4,
            ),
          _moodEntry(
            waveTrack('sza-0', artistId: 'sza'),
            valence: 0.26,
            arousal: -0.38,
          ),
          _moodEntry(
            waveTrack('daniel-0', artistId: 'daniel-caesar'),
            valence: 0.28,
            arousal: -0.36,
          ),
        ];
        final engine = MoodWaveEngine(
          moods: _MemoryMoods(tracks),
          globalEmbeddings: const WaveGlobals([]),
          temporalEmbeddings: const WaveTemporals([]),
          registry: _registry(),
          config: const MoodWaveConfig(batchSize: 5),
        );

        final session = WaveSession.startMood(
          targetValence: 0.2,
          targetArousal: -0.4,
          radius: 0.5,
          mode: MoodWaveMode.stay,
          startedAt: DateTime.utc(2026),
        );
        final batch = await engine.generate(session: session);

        final artists = batch.candidates
            .map((c) => c.track.artists.first.id)
            .toList();
        expect(artists, hasLength(5));
        for (var i = 1; i < artists.length; i++) {
          if (artists[i] == 'frank-ocean') {
            expect(
              artists[i - 1],
              isNot('frank-ocean'),
              reason:
                  'same artist should not appear back-to-back while '
                  'other artists are in the candidate pool ($artists)',
            );
          }
        }
        expect(
          artists.where((a) => a == 'frank-ocean').length,
          lessThanOrEqualTo(3),
        );
      },
    );

    test(
      'MoodWaveEngine keeps calm target free of high-arousal outliers',
      () async {
        final tracks = [
          _moodEntry(
            waveTrack('calm-1', artistId: 'a1'),
            valence: 0.1,
            arousal: -0.7,
          ),
          _moodEntry(
            waveTrack('calm-2', artistId: 'a2'),
            valence: 0.15,
            arousal: -0.65,
          ),
          _moodEntry(
            waveTrack('aggressive-1', artistId: 'a3'),
            valence: -0.6,
            arousal: 0.9,
          ),
          _moodEntry(
            waveTrack('aggressive-2', artistId: 'a4'),
            valence: -0.5,
            arousal: 0.85,
          ),
        ];
        final engine = MoodWaveEngine(
          moods: _MemoryMoods(tracks),
          globalEmbeddings: const WaveGlobals([]),
          temporalEmbeddings: const WaveTemporals([]),
          registry: _registry(),
          config: const MoodWaveConfig(batchSize: 2, maxRadiusExpansion: 0.3),
        );

        final batch = await engine.generate(
          session: WaveSession.startMood(
            targetValence: 0.1,
            targetArousal: -0.7,
            radius: 0.4,
            mode: MoodWaveMode.calm,
            startedAt: DateTime.utc(2026),
          ),
        );

        expect(batch.candidates.map((c) => c.track.id), ['calm-1', 'calm-2']);
      },
    );

    test(
      'TrackLikeLevel boosts liked, onRepeat, and masterpiece tracks in order',
      () async {
        final seed = waveTrack('seed', artistId: 'seed-artist');
        final plain = waveTrack('plain', artistId: 'a1');
        final liked = waveTrack(
          'liked',
          artistId: 'a2',
        ).copyWith(likeLevel: TrackLikeLevel.liked);
        final repeat = waveTrack(
          'repeat',
          artistId: 'a3',
        ).copyWith(likeLevel: TrackLikeLevel.onRepeat);
        final masterpiece = waveTrack(
          'masterpiece',
          artistId: 'a4',
        ).copyWith(likeLevel: TrackLikeLevel.masterpiece);

        // Identical audio embeddings so only likeLevel breaks the tie.
        final engine = TrackWaveEngine(
          tracks: WaveTracks([seed, plain, liked, repeat, masterpiece]),
          globalEmbeddings: WaveGlobals([
            waveGlobal('seed', [1, 0]),
            waveGlobal('plain', [0.85, 0.52]),
            waveGlobal('liked', [0.85, 0.52]),
            waveGlobal('repeat', [0.85, 0.52]),
            waveGlobal('masterpiece', [0.85, 0.52]),
          ]),
          temporalEmbeddings: const WaveTemporals([]),
          registry: _registry(),
          config: const TrackWaveConfig(batchSize: 4),
        );

        final batch = await engine.generate(
          session: WaveSession.startTrack(
            trackId: 'seed',
            trackTitle: 'Seed',
            seedAudioRevision: 1,
            startedAt: DateTime.utc(2026),
          ),
        );

        expect(batch.candidates.map((c) => c.track.id), [
          'masterpiece',
          'repeat',
          'liked',
          'plain',
        ]);
      },
    );

    test(
      'WaveOrchestrator excludes blocked tracks across all wave engines',
      () async {
        final tracks = [
          waveTrack('seed', artistId: 'seed-a'),
          waveTrack('blocked', artistId: 'b1'),
          waveTrack('allowed', artistId: 'b2'),
        ];
        final trackEngine = TrackWaveEngine(
          tracks: WaveTracks(tracks),
          globalEmbeddings: WaveGlobals([
            waveGlobal('seed', [1, 0]),
            waveGlobal('blocked', [0.99, 0.01]),
            waveGlobal('allowed', [0.9, 0.1]),
          ]),
          temporalEmbeddings: const WaveTemporals([]),
          registry: _registry(),
          config: const TrackWaveConfig(batchSize: 3),
        );
        final artistEngine = ArtistWaveEngine(
          tracks: WaveTracks(tracks),
          globalEmbeddings: WaveGlobals([
            waveGlobal('seed', [1, 0]),
            waveGlobal('blocked', [0.99, 0.01]),
            waveGlobal('allowed', [0.9, 0.1]),
          ]),
          temporalEmbeddings: const WaveTemporals([]),
          registry: _registry(),
          config: const ArtistWaveConfig(batchSize: 3),
        );
        final moodEngine = MoodWaveEngine(
          moods: const _MemoryMoods([]),
          globalEmbeddings: const WaveGlobals([]),
          temporalEmbeddings: const WaveTemporals([]),
          registry: _registry(),
          config: const MoodWaveConfig(),
        );
        final orchestrator = WaveOrchestrator(
          waveRecommendationEngine: WaveRecommendationEngine(
            mood: moodEngine,
            track: trackEngine,
            artist: artistEngine,
          ),
          blockedIds: () => {'blocked'},
        );

        final batch = await orchestrator.generateWave(
          WaveSession.startTrack(
            trackId: 'seed',
            trackTitle: 'Seed',
            seedAudioRevision: 1,
            startedAt: DateTime.utc(2026),
          ),
          currentTrackId: 'seed',
        );

        expect(batch, isNotNull);
        expect(batch!.candidates.map((c) => c.track.id), ['allowed']);
      },
    );
  });
}
