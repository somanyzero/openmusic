import 'dart:math' as math;

import 'package:owlsonic/layers/domain/entities/music_analysis.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_embedding.dart';
import 'package:owlsonic/layers/domain/entities/track_like_level.dart';
import 'package:owlsonic/layers/domain/entities/track_temporal_embedding.dart';
import 'package:owlsonic/layers/domain/repositories/track_embedding_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_temporal_embedding_repository.dart';
import 'package:owlsonic/layers/domain/services/temporal_dtw_similarity.dart';
import 'package:owlsonic/layers/domain/services/vector_similarity.dart';
import 'package:owlsonic/core/native/owlsonic_native_bridge.dart';
import 'package:owlsonic/core/services/music_analysis/music_analysis_model_registry.dart';

class AudioWaveLibraryData {
  const AudioWaveLibraryData({
    required this.tracks,
    required this.byId,
    required this.globals,
    required this.temporals,
  });

  final List<Track> tracks;
  final Map<String, Track> byId;
  final Map<String, TrackEmbedding> globals;
  final Map<String, TrackTemporalEmbedding> temporals;
}

class AudioWaveDataLoader {
  const AudioWaveDataLoader({
    required TrackRepository tracks,
    required TrackEmbeddingRepository globals,
    required TrackTemporalEmbeddingRepository temporals,
    required MusicAnalysisModelRegistry registry,
  }) : _tracks = tracks,
       _globals = globals,
       _temporals = temporals,
       _registry = registry;

  final TrackRepository _tracks;
  final TrackEmbeddingRepository _globals;
  final TrackTemporalEmbeddingRepository _temporals;
  final MusicAnalysisModelRegistry _registry;

  Future<AudioWaveLibraryData> load({
    Map<String, int> additionalAudioRevisions = const {},
  }) async {
    List<Track> tracks;
    try {
      tracks = await _tracks.getTracks();
    } on Object {
      tracks = const [];
    }
    final byId = <String, Track>{for (final track in tracks) track.id: track};
    final revisions = <String, int>{
      for (final track in tracks) track.id: track.audioRevision,
      ...additionalAudioRevisions,
    };
    MusicAnalysisModels? models;
    try {
      models = await _registry.getModels();
    } on Object {
      models = null;
    }
    final globalModel = models?.find(MusicAnalysisRepresentation.audioGlobal);
    final temporalModel = models?.find(
      MusicAnalysisRepresentation.audioTemporal,
    );
    return AudioWaveLibraryData(
      tracks: tracks,
      byId: byId,
      globals: globalModel == null
          ? const {}
          : await _loadGlobals(globalModel, revisions),
      temporals: temporalModel == null
          ? const {}
          : await _loadTemporals(temporalModel, revisions),
    );
  }

  Future<Map<String, TrackEmbedding>> _loadGlobals(
    MusicAnalysisModel model,
    Map<String, int> revisions,
  ) async {
    try {
      final values = await _globals.getBySpace(
        modality: TrackEmbeddingModality.audio,
        modelId: model.modelId,
        modelVersion: model.modelVersion,
        preprocessingVersion: model.preprocessingVersion,
        provider: TrackEmbeddingProvider.server,
      );
      return {
        for (final value in values)
          if (revisions[value.trackId] case final revision?
              when value.audioRevision == revision &&
                  value.dimensions == model.dimension &&
                  value.modality == TrackEmbeddingModality.audio &&
                  value.modelId == model.modelId &&
                  value.modelVersion == model.modelVersion &&
                  value.preprocessingVersion == model.preprocessingVersion &&
                  value.provider == TrackEmbeddingProvider.server)
            value.trackId: value,
      };
    } on Object {
      return const {};
    }
  }

  Future<Map<String, TrackTemporalEmbedding>> _loadTemporals(
    MusicAnalysisModel model,
    Map<String, int> revisions,
  ) async {
    try {
      final values = await _temporals.getBySpace(
        representation: model.representation.apiName,
        modelId: model.modelId,
        modelVersion: model.modelVersion,
        preprocessingVersion: model.preprocessingVersion,
        provider: TrackEmbeddingProvider.server,
      );
      return {
        for (final value in values)
          if (revisions[value.trackId] case final revision?
              when value.audioRevision == revision &&
                  value.dimension == model.dimension &&
                  value.representation == model.representation.apiName &&
                  value.modelId == model.modelId &&
                  value.modelVersion == model.modelVersion &&
                  value.preprocessingVersion == model.preprocessingVersion &&
                  value.provider == TrackEmbeddingProvider.server)
            value.trackId: value,
      };
    } on Object {
      return const {};
    }
  }
}

class AudioWaveScoring {
  const AudioWaveScoring._();

  static List<double>? normalizedCentroid(Iterable<List<double>> vectors) {
    final normalized = vectors
        .map(_normalize)
        .whereType<List<double>>()
        .toList();
    if (normalized.isEmpty) return null;
    final dimension = normalized.first.length;
    if (normalized.any((vector) => vector.length != dimension)) return null;
    final mean = List<double>.filled(dimension, 0);
    for (final vector in normalized) {
      for (var index = 0; index < dimension; index++) {
        mean[index] += vector[index] / normalized.length;
      }
    }
    return _normalize(mean);
  }

  static List<double>? blendedCentroid({
    required Iterable<List<double>> seedVectors,
    required Iterable<List<double>> recentVectors,
    required double recentWeight,
  }) {
    final seed = normalizedCentroid(seedVectors);
    final recent = normalizedCentroid(recentVectors);
    if (recent == null) return seed;
    if (seed == null) return recent;
    if (seed.length != recent.length) return seed;
    return _normalize([
      for (var index = 0; index < seed.length; index++)
        seed[index] * (1 - recentWeight) + recent[index] * recentWeight,
    ]);
  }

  static double? cosine(List<double>? profile, List<double> candidate) {
    if (profile == null || profile.length != candidate.length) return null;
    OwlsonicNativeBridge.ensureInitialized();
    try {
      return VectorSimilarity.cosine(profile, candidate);
    } on ArgumentError {
      return null;
    }
  }

  static double normalizeCosine(double cosine) {
    if (!cosine.isFinite) return 0;
    return ((cosine.clamp(-1, 1) + 1) / 2).toDouble();
  }

  /// Ranks candidate vectors against [profile], dispatching to a single Rust
  /// SIMD batch call (`owlsonic_score_candidates_batch_f32`) when available.
  static List<({String id, double cosine, double similarity})>
  rankGlobalCandidates(
    List<double> profile,
    List<({String id, List<double> vector})> entries,
  ) {
    if (entries.isEmpty || profile.isEmpty) return const [];
    OwlsonicNativeBridge.ensureInitialized();
    final dim = profile.length;
    final compatible = <({String id, List<double> vector})>[
      for (final entry in entries)
        if (entry.vector.length == dim) entry,
    ];
    if (compatible.length >= 8) {
      final batchScores = VectorSimilarity.accelerator?.tryScoreCandidatesBatch(
        profile,
        [for (final entry in compatible) entry.vector],
        dim,
      );
      if (batchScores != null && batchScores.length == compatible.length) {
        final ranked = <({String id, double cosine, double similarity})>[];
        for (var i = 0; i < compatible.length; i++) {
          final sim = batchScores[i];
          if (!sim.isFinite) continue;
          final clampedSim = sim.clamp(0.0, 1.0);
          ranked.add((
            id: compatible[i].id,
            cosine: (clampedSim * 2.0 - 1.0).clamp(-1.0, 1.0),
            similarity: clampedSim,
          ));
        }
        ranked.sort((left, right) {
          final cmp = right.similarity.compareTo(left.similarity);
          return cmp != 0 ? cmp : left.id.compareTo(right.id);
        });
        return ranked;
      }
    }

    final ranked = <({String id, double cosine, double similarity})>[];
    for (final entry in compatible) {
      final cos = cosine(profile, entry.vector);
      if (cos == null) continue;
      ranked.add((id: entry.id, cosine: cos, similarity: normalizeCosine(cos)));
    }
    ranked.sort((left, right) {
      final cmp = right.similarity.compareTo(left.similarity);
      return cmp != 0 ? cmp : left.id.compareTo(right.id);
    });
    return ranked;
  }

  static double? meanTemporal(
    Iterable<List<TemporalAnalysisSegment>> profiles,
    List<TemporalAnalysisSegment> candidate,
  ) {
    OwlsonicNativeBridge.ensureInitialized();
    final scores = <double>[];
    const dtw = TemporalDtwSimilarity();
    for (final profile in profiles) {
      try {
        scores.add(dtw.compare(profile, candidate).rankingScore);
      } on ArgumentError {
        // A malformed/incompatible trajectory is an unavailable signal.
      }
    }
    if (scores.isEmpty) return null;
    return scores.fold<double>(0, (sum, value) => sum + value) / scores.length;
  }

  static double? blendedTemporal({
    required Iterable<List<TemporalAnalysisSegment>> seedProfiles,
    required Iterable<List<TemporalAnalysisSegment>> recentProfiles,
    required List<TemporalAnalysisSegment> candidate,
    required double recentWeight,
  }) {
    final seed = meanTemporal(seedProfiles, candidate);
    final recent = meanTemporal(recentProfiles, candidate);
    if (recent == null) return seed;
    if (seed == null) return recent;
    return seed * (1 - recentWeight) + recent * recentWeight;
  }

  static ({double score, double availableWeight}) weightedScore({
    required double? globalSimilarity,
    required double? temporalSimilarity,
    required double globalWeight,
    required double temporalWeight,
  }) {
    if (globalWeight < 0 || temporalWeight < 0) {
      throw ArgumentError('Audio Wave weights must not be negative');
    }
    var weighted = 0.0;
    var available = 0.0;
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

  static double applyLikeBoost(double baseScore, TrackLikeLevel likeLevel) {
    if (likeLevel == TrackLikeLevel.none) return baseScore;
    return (baseScore + likeLevel.waveScoreBoost).clamp(0.0, 1.0);
  }

  /// Selects up to [limit] candidates from a score-sorted list while avoiding
  /// consecutive repeats of the same primary artist and capping a single
  /// artist to [maxPerArtist] per batch whenever alternative artists exist.
  static List<T> diversifyByArtist<T>(
    List<T> sortedCandidates, {
    required int limit,
    required String? Function(T candidate) primaryArtistId,
    int maxPerArtist = 2,
  }) {
    if (limit <= 0 || sortedCandidates.isEmpty) return const [];
    if (sortedCandidates.length <= 1) {
      return sortedCandidates.take(limit).toList(growable: false);
    }

    final remaining = List<T>.of(sortedCandidates);
    final selected = <T>[];
    final artistCounts = <String, int>{};
    String? lastArtistId;

    while (selected.length < limit && remaining.isNotEmpty) {
      var chosenIndex = -1;

      // Pass 1: different artist from previous AND under maxPerArtist cap.
      for (var i = 0; i < remaining.length; i++) {
        final artistId = primaryArtistId(remaining[i]);
        final count = artistId == null ? 0 : (artistCounts[artistId] ?? 0);
        final isRepeat = artistId != null && artistId == lastArtistId;
        if (!isRepeat && count < maxPerArtist) {
          chosenIndex = i;
          break;
        }
      }

      // Pass 2: allow reaching/exceeding cap if no different artist under cap,
      // but still prefer avoiding back-to-back repeat.
      if (chosenIndex == -1) {
        for (var i = 0; i < remaining.length; i++) {
          final artistId = primaryArtistId(remaining[i]);
          if (artistId == null || artistId != lastArtistId) {
            chosenIndex = i;
            break;
          }
        }
      }

      // Pass 3: fallback to highest-scored remaining candidate.
      if (chosenIndex == -1) {
        chosenIndex = 0;
      }

      final chosen = remaining.removeAt(chosenIndex);
      selected.add(chosen);
      final artistId = primaryArtistId(chosen);
      lastArtistId = artistId;
      if (artistId != null) {
        artistCounts[artistId] = (artistCounts[artistId] ?? 0) + 1;
      }
    }
    return selected;
  }

  static List<double>? _normalize(List<double> vector) {
    if (vector.isEmpty || vector.any((value) => !value.isFinite)) return null;
    final norm = math.sqrt(
      vector.fold<double>(0, (sum, value) => sum + value * value),
    );
    if (!norm.isFinite || norm == 0) return null;
    return [for (final value in vector) value / norm];
  }
}

bool isPlayableWaveTrack(Track track) =>
    track.isReadyToPlay && track.source.isAvailable;

String? primaryWaveArtistId(Track track) =>
    track.artists.isEmpty ? null : track.artists.first.id;
