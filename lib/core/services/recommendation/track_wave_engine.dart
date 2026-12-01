import 'package:owlsonic/layers/domain/entities/wave_session.dart';
import 'package:owlsonic/layers/domain/repositories/track_embedding_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_temporal_embedding_repository.dart';
import 'package:owlsonic/core/services/music_analysis/music_analysis_model_registry.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'audio_wave_support.dart';
import 'track_wave_config.dart';
import 'wave_recommendation_strategy.dart';

class TrackWaveEngine implements WaveRecommendationStrategy {
  TrackWaveEngine({
    required TrackRepository tracks,
    required TrackEmbeddingRepository globalEmbeddings,
    required TrackTemporalEmbeddingRepository temporalEmbeddings,
    required MusicAnalysisModelRegistry registry,
    required TrackWaveConfig config,
    bool Function(Track track)? isPlayable,
  }) : _isPlayable = isPlayable ?? isPlayableWaveTrack,
       _loader = AudioWaveDataLoader(
         tracks: tracks,
         globals: globalEmbeddings,
         temporals: temporalEmbeddings,
         registry: registry,
       ),
       _config = config;

  final AudioWaveDataLoader _loader;

  /// Eligibility filter (e.g. offline-aware); ranking is unaffected.
  final bool Function(Track track) _isPlayable;
  final TrackWaveConfig _config;

  TrackWaveConfig get config => _config;

  @override
  WaveSourceType get sourceType => WaveSourceType.track;

  Future<WaveRecommendationBatch> generate({
    required WaveSession session,
    String? currentTrackId,
    Set<String> queuedTrackIds = const {},
  }) => generateWave(
    session: session,
    currentTrackId: currentTrackId,
    queuedTrackIds: queuedTrackIds,
  );

  @override
  Future<WaveRecommendationBatch> generateWave({
    required WaveSession session,
    String? currentTrackId,
    Set<String> queuedTrackIds = const {},
  }) async {
    final source = session.source;
    if (source is! TrackWaveSource) {
      throw ArgumentError('TrackWaveEngine requires a TrackWaveSource');
    }
    final extraRevisions = source.seedAudioRevision == null
        ? const <String, int>{}
        : {source.trackId: source.seedAudioRevision!};
    final data = await _loader.load(additionalAudioRevisions: extraRevisions);
    final recentProfileIds =
        session.profileTrackIds.length <= _config.recentContextSize
        ? session.profileTrackIds
        : session.profileTrackIds.sublist(
            session.profileTrackIds.length - _config.recentContextSize,
          );
    final seedVectors = [
      if (data.globals[source.trackId] case final embedding?) embedding.vector,
    ];
    final recentVectors = [
      for (final id in recentProfileIds)
        if (data.globals[id] case final embedding?) embedding.vector,
    ];
    final profile = AudioWaveScoring.blendedCentroid(
      seedVectors: seedVectors,
      recentVectors: recentVectors,
      recentWeight: _config.recentProfileWeight,
    );
    if (profile == null) {
      return WaveRecommendationBatch(candidates: const [], session: session);
    }

    final excluded = <String>{
      source.trackId,
      ...session.recentTrackIds,
      ...session.cycleTrackIds,
      ...queuedTrackIds,
      ?currentTrackId,
    };
    final globalRanked = AudioWaveScoring.rankGlobalCandidates(profile, [
      for (final track in data.tracks)
        if (!excluded.contains(track.id) && _isPlayable(track))
          if (data.globals[track.id] case final embedding?)
            (id: track.id, vector: embedding.vector),
    ]);
    final pool = globalRanked.take(_config.globalCandidatePoolSize);
    final seedTemporal = [
      if (data.temporals[source.trackId] case final embedding?)
        embedding.segments,
    ];
    final recentTemporal = [
      for (final id in recentProfileIds)
        if (data.temporals[id] case final embedding?) embedding.segments,
    ];
    final candidates = <WaveCandidate>[];
    for (final global in pool) {
      final temporal = data.temporals[global.id];
      final temporalSimilarity = temporal == null
          ? null
          : AudioWaveScoring.blendedTemporal(
              seedProfiles: seedTemporal,
              recentProfiles: recentTemporal,
              candidate: temporal.segments,
              recentWeight: _config.recentProfileWeight,
            );
      final score = AudioWaveScoring.weightedScore(
        globalSimilarity: global.similarity,
        temporalSimilarity: temporalSimilarity,
        globalWeight: _config.globalWeight,
        temporalWeight: _config.temporalWeight,
      );
      final track = data.byId[global.id]!;
      candidates.add(
        WaveCandidate(
          track: track,
          globalCosineSimilarity: global.cosine,
          globalSimilarity: global.similarity,
          temporalSimilarity: temporalSimilarity,
          finalScore: AudioWaveScoring.applyLikeBoost(
            score.score,
            track.likeLevel,
          ),
          availableWeight: score.availableWeight,
        ),
      );
    }
    candidates.sort(_compareCandidates);
    final selected = AudioWaveScoring.diversifyByArtist(
      candidates,
      limit: _config.batchSize,
      primaryArtistId: (candidate) => primaryWaveArtistId(candidate.track),
    );
    return WaveRecommendationBatch(
      candidates: selected,
      session: session.withGeneratedTracks(
        selected.map((candidate) => candidate.track.id),
      ),
    );
  }

  static int _compareCandidates(WaveCandidate left, WaveCandidate right) {
    final finalScore = right.finalScore.compareTo(left.finalScore);
    if (finalScore != 0) return finalScore;
    final global = (right.globalSimilarity ?? -1).compareTo(
      left.globalSimilarity ?? -1,
    );
    if (global != 0) return global;
    return left.track.id.compareTo(right.track.id);
  }
}
