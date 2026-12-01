import 'dart:math' as math;

import '../../../layers/domain/entities/mood_map.dart';
import '../../../layers/domain/entities/mood_wave.dart';
import '../../../layers/domain/entities/music_analysis.dart';
import '../../../layers/domain/entities/track_embedding.dart';
import '../../../layers/domain/entities/track_temporal_embedding.dart';
import '../../../layers/domain/repositories/mood_map_repository.dart';
import '../../../layers/domain/repositories/track_embedding_repository.dart';
import '../../../layers/domain/repositories/track_temporal_embedding_repository.dart';
import '../music_analysis/music_analysis_model_registry.dart';
import '../../../layers/domain/entities/track.dart';
import 'audio_wave_support.dart';
import 'mood_wave_config.dart';
import 'wave_recommendation_strategy.dart';

class MoodWaveEngine implements WaveRecommendationStrategy {
  MoodWaveEngine({
    required MoodMapRepository moods,
    required TrackEmbeddingRepository globalEmbeddings,
    required TrackTemporalEmbeddingRepository temporalEmbeddings,
    required MusicAnalysisModelRegistry registry,
    required MoodWaveConfig config,
    bool Function(Track track)? isPlayable,
  }) : _isPlayable = isPlayable ?? isPlayableWaveTrack,
       _moods = moods,
       _globalEmbeddings = globalEmbeddings,
       _temporalEmbeddings = temporalEmbeddings,
       _registry = registry,
       _config = config;

  final MoodMapRepository _moods;
  final TrackEmbeddingRepository _globalEmbeddings;
  final TrackTemporalEmbeddingRepository _temporalEmbeddings;
  final MusicAnalysisModelRegistry _registry;

  /// Eligibility filter (e.g. offline-aware); ranking is unaffected.
  final bool Function(Track track) _isPlayable;
  final MoodWaveConfig _config;

  MoodWaveConfig get config => _config;

  @override
  WaveSourceType get sourceType => WaveSourceType.mood;

  @override
  Future<WaveRecommendationBatch> generateWave({
    required WaveSession session,
    String? currentTrackId,
    Set<String> queuedTrackIds = const {},
  }) => generate(
    session: session,
    currentTrackId: currentTrackId,
    queuedTrackIds: queuedTrackIds,
  );

  Future<MoodWaveBatch> generate({
    required MoodWaveSession session,
    String? currentTrackId,
    Set<String> queuedTrackIds = const {},
  }) async {
    final moodEntries = await _moods.loadTracks();
    final allById = <String, MoodMapTrack>{
      for (final entry in moodEntries) entry.track.id: entry,
    };
    final profileIds = _profileIds(session);
    final recentMood = _meanMood(profileIds, allById);
    final effectiveTarget = effectiveTargetFor(
      session: session,
      recentMood: recentMood,
      config: _config,
    );

    final excludedIds = <String>{
      ...session.recentTrackIds,
      ...session.cycleTrackIds,
      ...queuedTrackIds,
      ?session.seedTrackId,
      ?currentTrackId,
    };
    final available = <String, MoodMapTrack>{};
    for (final entry in moodEntries) {
      final track = entry.track;
      if (available.containsKey(track.id) ||
          excludedIds.contains(track.id) ||
          !_isPlayable(track) ||
          !_validMood(entry.valence, entry.arousal)) {
        continue;
      }
      available[track.id] = entry;
    }

    if (available.isEmpty) {
      return MoodWaveBatch(
        candidates: const [],
        session: session.withGeneratedTracks(
          const [],
          effectiveTarget: effectiveTarget,
        ),
        effectiveRadius: session.radius,
        eligibleTrackCount: 0,
      );
    }

    final distances = {
      for (final entry in available.values)
        entry.track.id: moodDistance(
          trackValence: entry.valence,
          trackArousal: entry.arousal,
          targetValence: effectiveTarget.valence,
          targetArousal: effectiveTarget.arousal,
        ),
    };
    final eligibleTrackCount = distances.values
        .where((distance) => distance <= session.radius)
        .length;
    final sigma = adaptiveSigma(
      available.values,
      mode: session.mode,
      config: _config,
    );
    final poolIds = available.keys.toList(growable: false);

    final models = await _loadModels();
    final globalModel = models?.find(MusicAnalysisRepresentation.audioGlobal);
    final temporalModel = models?.find(
      MusicAnalysisRepresentation.audioTemporal,
    );
    final allowedAudioRevisions = <String, int>{
      for (final entry in allById.values)
        entry.track.id: entry.track.audioRevision,
    };
    final seedId = session.seedTrackId;
    final seedRevision = session.seedAudioRevision;
    if (seedId != null && seedRevision != null) {
      allowedAudioRevisions[seedId] = seedRevision;
    }
    final globals = globalModel == null
        ? const <String, TrackEmbedding>{}
        : await _loadGlobals(globalModel, allowedAudioRevisions);
    final temporals = temporalModel == null
        ? const <String, TrackTemporalEmbedding>{}
        : await _loadTemporals(temporalModel, allowedAudioRevisions);

    final recentProfileIds = _recentProfileIds(session);
    final recentWeight = 1.0 - _config.seedProfileWeightForMode(session.mode);
    final seedGlobals = [
      if (seedId != null && globals[seedId] != null) globals[seedId]!.vector,
    ];
    final recentGlobals = [
      for (final id in recentProfileIds)
        if (globals[id] case final embedding?) embedding.vector,
    ];
    final globalProfile = AudioWaveScoring.blendedCentroid(
      seedVectors: seedGlobals,
      recentVectors: recentGlobals,
      recentWeight: recentWeight,
    );
    final seedTemporals = [
      if (seedId != null && temporals[seedId] != null)
        temporals[seedId]!.segments,
    ];
    final recentTemporals = [
      for (final id in recentProfileIds)
        if (temporals[id] case final embedding?) embedding.segments,
    ];

    final rawCosines = <String, double>{};
    if (globalProfile != null) {
      final rankedGlobals = AudioWaveScoring.rankGlobalCandidates(
        globalProfile,
        [
          for (final id in poolIds)
            if (globals[id] case final embedding?)
              (id: id, vector: embedding.vector),
        ],
      );
      for (final item in rankedGlobals) {
        rawCosines[item.id] = item.cosine;
      }
    }
    final contrastCosines = normalizeCosinePool(rawCosines);

    final candidates = <MoodWaveCandidate>[];
    for (final id in poolIds) {
      final entry = available[id]!;
      final distance = distances[id]!;
      final globalCosine = rawCosines[id];
      final globalSimilarity = contrastCosines[id];
      final candidateTemporal = temporals[id];
      final temporalSimilarity =
          (seedTemporals.isEmpty && recentTemporals.isEmpty) ||
              candidateTemporal == null
          ? null
          : AudioWaveScoring.blendedTemporal(
              seedProfiles: seedTemporals,
              recentProfiles: recentTemporals,
              candidate: candidateTemporal.segments,
              recentWeight: recentWeight,
            );
      final moodProximity = gaussianMoodProximity(distance, sigma: sigma);
      final score = weightedScore(
        moodProximity: moodProximity,
        globalSimilarity: globalSimilarity,
        temporalSimilarity: temporalSimilarity,
        moodWeight: _config.moodWeight,
        globalWeight: _config.globalWeight,
        temporalWeight: _config.temporalWeight,
      );
      candidates.add(
        MoodWaveCandidate(
          track: entry.track,
          position: MoodPoint(valence: entry.valence, arousal: entry.arousal),
          distance: distance,
          moodProximity: moodProximity,
          globalCosineSimilarity: globalCosine,
          globalSimilarity: globalSimilarity,
          temporalSimilarity: temporalSimilarity,
          finalScore: AudioWaveScoring.applyLikeBoost(
            score.score,
            entry.track.likeLevel,
          ),
          availableWeight: score.availableWeight,
          withinRequestedRadius: distance <= session.radius,
        ),
      );
    }
    candidates.sort((left, right) {
      final scoreOrder = right.finalScore.compareTo(left.finalScore);
      if (scoreOrder != 0) return scoreOrder;
      final distanceOrder = left.distance.compareTo(right.distance);
      if (distanceOrder != 0) return distanceOrder;
      return left.track.id.compareTo(right.track.id);
    });
    final selected = AudioWaveScoring.diversifyByArtist(
      candidates,
      limit: _config.batchSize,
      primaryArtistId: (candidate) => primaryWaveArtistId(candidate.track),
    );
    final effectiveRadius = selected.isEmpty
        ? session.radius
        : selected.fold<double>(
            session.radius,
            (maxRadius, item) => math.max(maxRadius, item.distance),
          );
    return MoodWaveBatch(
      candidates: selected,
      session: session.withGeneratedTracks(
        selected.map((candidate) => candidate.track.id),
        effectiveTarget: effectiveTarget,
      ),
      effectiveRadius: effectiveRadius,
      eligibleTrackCount: eligibleTrackCount,
    );
  }

  static double moodDistance({
    required double trackValence,
    required double trackArousal,
    required double targetValence,
    required double targetArousal,
  }) {
    final valenceDelta = trackValence - targetValence;
    final arousalDelta = trackArousal - targetArousal;
    return math.sqrt(valenceDelta * valenceDelta + arousalDelta * arousalDelta);
  }

  static double normalizeMoodProximity(
    double distance, {
    double normalizationDistance = 2.8284271247461903,
  }) {
    if (!distance.isFinite || !normalizationDistance.isFinite) return 0;
    if (normalizationDistance <= 0) {
      throw ArgumentError.value(normalizationDistance, 'normalizationDistance');
    }
    return (1 - distance / normalizationDistance).clamp(0, 1).toDouble();
  }

  /// Smooth Gaussian proximity around the chosen mood point in `[0, 1]`.
  static double gaussianMoodProximity(
    double distance, {
    required double sigma,
  }) {
    if (!distance.isFinite || !sigma.isFinite || sigma <= 0) return 0;
    return math.exp(-(distance * distance) / (2 * sigma * sigma)).clamp(0.0, 1.0);
  }

  /// Adapts Gaussian width [sigma] to the real valence/arousal spread of the
  /// library so compressed emotion clouds still separate tracks cleanly.
  static double adaptiveSigma(
    Iterable<MoodMapTrack> tracks, {
    required MoodWaveMode mode,
    required MoodWaveConfig config,
  }) {
    final list = tracks is List<MoodMapTrack> ? tracks : tracks.toList();
    if (list.length < 8) return config.baseSigmaForMode(mode);
    var meanV = 0.0;
    var meanA = 0.0;
    for (final entry in list) {
      meanV += entry.valence;
      meanA += entry.arousal;
    }
    meanV /= list.length;
    meanA /= list.length;
    var sumSq = 0.0;
    for (final entry in list) {
      final dv = entry.valence - meanV;
      final da = entry.arousal - meanA;
      sumSq += dv * dv + da * da;
    }
    final spread = math.sqrt(sumSq / list.length).clamp(0.12, 0.60);
    final factor = switch (mode) {
      MoodWaveMode.stay => 0.55,
      MoodWaveMode.lift => 0.80,
      MoodWaveMode.calm => 0.80,
      MoodWaveMode.explore => 1.25,
    };
    return (spread * factor).clamp(0.08, 0.65);
  }

  /// Maps raw CLAP cosines to `[0, 1]` using pool-relative contrast when
  /// enough candidates exist so CLAP anisotropy does not flatten differences.
  static Map<String, double> normalizeCosinePool(Map<String, double> cosines) {
    if (cosines.isEmpty) return const {};
    if (cosines.length < 4) {
      return {
        for (final entry in cosines.entries)
          entry.key: normalizeCosine(entry.value),
      };
    }
    final sorted = cosines.values.toList()..sort();
    final lowIndex = (sorted.length * 0.10).floor().clamp(0, sorted.length - 1);
    final low = sorted[lowIndex];
    final high = sorted.last;
    final span = math.max(0.05, high - low);
    return {
      for (final entry in cosines.entries)
        entry.key: ((entry.value - low) / span).clamp(0.0, 1.0).toDouble(),
    };
  }

  static double normalizeCosine(double cosine) {
    if (!cosine.isFinite) return 0;
    return ((cosine.clamp(-1, 1) + 1) / 2).toDouble();
  }

  static ({double score, double availableWeight}) weightedScore({
    required double moodProximity,
    required double? globalSimilarity,
    required double? temporalSimilarity,
    double moodWeight = 0.50,
    double globalWeight = 0.30,
    double temporalWeight = 0.20,
  }) {
    if (moodWeight < 0 || globalWeight < 0 || temporalWeight < 0) {
      throw ArgumentError('Mood Wave weights must not be negative');
    }
    var weighted = moodWeight * moodProximity.clamp(0, 1);
    var available = moodWeight;
    if (globalSimilarity != null) {
      weighted += globalWeight * globalSimilarity.clamp(0, 1);
      available += globalWeight;
    }
    if (temporalSimilarity != null) {
      weighted += temporalWeight * temporalSimilarity.clamp(0, 1);
      available += temporalWeight;
    }
    if (available == 0) return (score: 0, availableWeight: 0);
    return (score: weighted / available, availableWeight: available);
  }

  static MoodPoint effectiveTargetFor({
    required MoodWaveSession session,
    required MoodPoint? recentMood,
    required MoodWaveConfig config,
  }) {
    MoodPoint blend(double userWeight) {
      if (recentMood == null) return session.userTarget;
      return MoodPoint(
        valence:
            userWeight * session.userTarget.valence +
            (1 - userWeight) * recentMood.valence,
        arousal:
            userWeight * session.userTarget.arousal +
            (1 - userWeight) * recentMood.arousal,
      );
    }

    return switch (session.mode) {
      MoodWaveMode.stay => blend(config.stayUserTargetWeight),
      MoodWaveMode.explore => blend(config.exploreUserTargetWeight),
      MoodWaveMode.lift => _shift(
        session.generationCount == 0
            ? blend(config.stayUserTargetWeight)
            : session.effectiveTarget,
        valence: config.liftValenceStep,
        arousal: config.liftArousalStep,
      ),
      MoodWaveMode.calm => _shift(
        session.generationCount == 0
            ? blend(config.stayUserTargetWeight)
            : session.effectiveTarget,
        valence: config.calmValenceStep,
        arousal: -config.calmArousalStep,
      ),
    };
  }

  static List<double>? normalizedMean(List<List<double>> vectors) {
    if (vectors.isEmpty) return null;
    final dimension = vectors.first.length;
    if (dimension == 0 || vectors.any((vector) => vector.length != dimension)) {
      return null;
    }
    final mean = List<double>.filled(dimension, 0);
    for (final vector in vectors) {
      for (var index = 0; index < dimension; index++) {
        mean[index] += vector[index] / vectors.length;
      }
    }
    final norm = math.sqrt(
      mean.fold<double>(0, (sum, value) => sum + value * value),
    );
    if (!norm.isFinite || norm == 0) return null;
    return [for (final value in mean) value / norm];
  }

  List<String> _recentProfileIds(MoodWaveSession session) {
    final recent = session.profileTrackIds;
    if (recent.isEmpty) return const [];
    return recent.length <= _config.recentContextSize
        ? recent
        : recent.sublist(recent.length - _config.recentContextSize);
  }

  List<String> _profileIds(MoodWaveSession session) {
    final recent = _recentProfileIds(session);
    if (recent.isNotEmpty) return recent;
    return session.seedTrackId == null ? const [] : [session.seedTrackId!];
  }

  static MoodPoint? _meanMood(
    List<String> ids,
    Map<String, MoodMapTrack> tracks,
  ) {
    final values = <MoodMapTrack>[for (final id in ids) ?tracks[id]];
    if (values.isEmpty) return null;
    return MoodPoint(
      valence:
          values.fold<double>(0, (sum, entry) => sum + entry.valence) /
          values.length,
      arousal:
          values.fold<double>(0, (sum, entry) => sum + entry.arousal) /
          values.length,
    );
  }

  static MoodPoint _shift(
    MoodPoint point, {
    required double valence,
    required double arousal,
  }) => MoodPoint(
    valence: (point.valence + valence).clamp(-1, 1).toDouble(),
    arousal: (point.arousal + arousal).clamp(-1, 1).toDouble(),
  );

  static bool _validMood(double valence, double arousal) =>
      valence.isFinite &&
      arousal.isFinite &&
      valence >= -1 &&
      valence <= 1 &&
      arousal >= -1 &&
      arousal <= 1;

  Future<MusicAnalysisModels?> _loadModels() async {
    try {
      return await _registry.getModels();
    } on Object {
      return null;
    }
  }

  Future<Map<String, TrackEmbedding>> _loadGlobals(
    MusicAnalysisModel model,
    Map<String, int> allowedAudioRevisions,
  ) async {
    try {
      final values = await _globalEmbeddings.getBySpace(
        modality: TrackEmbeddingModality.audio,
        modelId: model.modelId,
        modelVersion: model.modelVersion,
        preprocessingVersion: model.preprocessingVersion,
        provider: TrackEmbeddingProvider.server,
      );
      return {
        for (final value in values)
          if (allowedAudioRevisions[value.trackId] case final audioRevision?
              when value.audioRevision == audioRevision &&
                  value.dimensions == model.dimension)
            value.trackId: value,
      };
    } on Object {
      return const {};
    }
  }

  Future<Map<String, TrackTemporalEmbedding>> _loadTemporals(
    MusicAnalysisModel model,
    Map<String, int> allowedAudioRevisions,
  ) async {
    try {
      final values = await _temporalEmbeddings.getBySpace(
        representation: model.representation.apiName,
        modelId: model.modelId,
        modelVersion: model.modelVersion,
        preprocessingVersion: model.preprocessingVersion,
        provider: TrackEmbeddingProvider.server,
      );
      return {
        for (final value in values)
          if (allowedAudioRevisions[value.trackId] case final audioRevision?
              when value.audioRevision == audioRevision &&
                  value.dimension == model.dimension)
            value.trackId: value,
      };
    } on Object {
      return const {};
    }
  }
}
