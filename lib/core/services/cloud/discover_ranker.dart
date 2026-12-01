import 'dart:math' as math;

import 'package:owlsonic/layers/domain/entities/cloud/cloud_models.dart';
import 'package:owlsonic/layers/domain/entities/track_embedding.dart';
import 'package:owlsonic/layers/domain/repositories/listening_summary_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_embedding_repository.dart';

/// Pre-computed user taste vector in a specific audio embedding space.
class DiscoverTasteCentroid {
  const DiscoverTasteCentroid({
    required this.modelId,
    required this.modelVersion,
    required this.vector,
  });

  final String modelId;
  final String modelVersion;
  final List<double> vector;

  String get spaceKey => '$modelId|$modelVersion|${vector.length}';
}

/// Ranks candidates against recent listening in the same embedding space.
/// With no comparable local audio, server order is preserved.
class DiscoverRanker {
  const DiscoverRanker({required this.listening, required this.embeddings});

  final ListeningSummaryRepository listening;
  final TrackEmbeddingRepository embeddings;

  /// Computes the dominant audio taste centroid from recent plays, or null when
  /// recent plays have no valid non-zero audio embeddings.
  Future<DiscoverTasteCentroid?> computeTasteCentroid({int limit = 20}) async {
    final ids = await listening.getRecentTrackIds(limit: limit);
    if (ids.isEmpty) return null;
    final loadedByTrack = <String, List<TrackEmbedding>>{};
    final bySpace =
        <
          String,
          ({String modelId, String modelVersion, List<List<double>> vectors})
        >{};
    for (final id in ids) {
      final trackEmbeddings = loadedByTrack[id] ??= await embeddings
          .getForTrack(id);
      for (final embedding in trackEmbeddings) {
        if (embedding.modality != TrackEmbeddingModality.audio) continue;
        if (!_isValidNonZeroVector(embedding.vector)) continue;
        final key =
            '${embedding.modelId}|${embedding.modelVersion}|${embedding.vector.length}';
        final bucket = bySpace.putIfAbsent(
          key,
          () => (
            modelId: embedding.modelId,
            modelVersion: embedding.modelVersion,
            vectors: <List<double>>[],
          ),
        );
        bucket.vectors.add(embedding.vector);
      }
    }
    if (bySpace.isEmpty) return null;
    final best = bySpace.entries.reduce(
      (left, right) =>
          right.value.vectors.length > left.value.vectors.length ? right : left,
    );
    final vectors = best.value.vectors;
    if (vectors.isEmpty || vectors.first.isEmpty) return null;
    final centroid = List<double>.filled(vectors.first.length, 0);
    for (final vector in vectors) {
      for (var i = 0; i < centroid.length; i++) {
        centroid[i] += vector[i] / vectors.length;
      }
    }
    if (!_isValidNonZeroVector(centroid)) return null;
    return DiscoverTasteCentroid(
      modelId: best.value.modelId,
      modelVersion: best.value.modelVersion,
      vector: centroid,
    );
  }

  Future<List<DiscoverCandidate>> rank(
    List<DiscoverCandidate> candidates, {
    DiscoverTasteCentroid? tasteCentroid,
  }) async {
    if (candidates.length <= 1) return List.of(candidates);
    final taste = tasteCentroid != null
        ? (_isValidNonZeroVector(tasteCentroid.vector) ? tasteCentroid : null)
        : await computeTasteCentroid();
    if (taste == null) return List.of(candidates);

    final centroid = taste.vector;
    var centroidNormSq = 0.0;
    for (final value in centroid) {
      centroidNormSq += value * value;
    }
    if (!centroidNormSq.isFinite || centroidNormSq <= 0) {
      return List.of(candidates);
    }
    final targetKey = taste.spaceKey;

    double? score(DiscoverCandidate candidate) {
      final analysis = candidate.analysis;
      final vector = analysis.embedding;
      if (vector.length != centroid.length) return null;
      if ('${analysis.embeddingModel}|${analysis.embeddingVersion}|${vector.length}' !=
          targetKey) {
        return null;
      }
      var dot = 0.0;
      var candidateNormSq = 0.0;
      for (var i = 0; i < centroid.length; i++) {
        final v = vector[i];
        if (!v.isFinite) return null;
        dot += centroid[i] * v;
        candidateNormSq += v * v;
      }
      if (candidateNormSq <= 0 || !candidateNormSq.isFinite) return null;
      final denom = math.sqrt(centroidNormSq * candidateNormSq);
      if (denom <= 0 || !denom.isFinite) return null;
      final cosine = dot / denom;
      return cosine.isFinite ? cosine : null;
    }

    final scored =
        [
          for (var i = 0; i < candidates.length; i++)
            (index: i, candidate: candidates[i], score: score(candidates[i])),
        ]..sort((left, right) {
          final leftScore = left.score;
          final rightScore = right.score;
          if (leftScore == null && rightScore == null) {
            return left.index.compareTo(right.index);
          }
          if (leftScore == null) return 1;
          if (rightScore == null) return -1;
          final difference = rightScore.compareTo(leftScore);
          return difference == 0
              ? left.index.compareTo(right.index)
              : difference;
        });
    return [for (final entry in scored) entry.candidate];
  }

  static bool _isValidNonZeroVector(List<double> vector) {
    if (vector.isEmpty) return false;
    var normSq = 0.0;
    for (final value in vector) {
      if (!value.isFinite) return false;
      normSq += value * value;
    }
    return normSq.isFinite && normSq > 0;
  }
}
