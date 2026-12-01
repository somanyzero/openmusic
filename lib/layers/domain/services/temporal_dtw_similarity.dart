import 'dart:math' as math;
import 'dart:typed_data';

import 'package:owlsonic/layers/domain/entities/music_analysis.dart';
import 'temporal_aligned_similarity.dart';
import 'vector_similarity.dart';

class TemporalDtwSimilarity {
  const TemporalDtwSimilarity();

  /// Uses local distance `1 - cosine`. The optimal accumulated DTW cost is
  /// divided by its path length. UI rankingScore is `1 / (1 + rawDistance)`;
  /// it is deliberately not presented as a cosine score.
  TemporalSimilarityScore compare(
    List<TemporalAnalysisSegment> a,
    List<TemporalAnalysisSegment> b,
  ) {
    if (a.isEmpty || b.isEmpty) throw ArgumentError('Empty trajectory');
    final dimensions = a.first.dimensions;
    if (dimensions <= 0 ||
        a.any((segment) => segment.dimensions != dimensions) ||
        b.any((segment) => segment.dimensions != dimensions)) {
      throw ArgumentError('Trajectory dimensions do not match');
    }

    final accel = VectorSimilarity.accelerator;
    if (accel != null && a.length * b.length * dimensions >= 256) {
      final accelerated = accel.tryTemporalDtw(
        [for (final s in a) s.vector],
        [for (final s in b) s.vector],
        dimensions,
      );
      if (accelerated != null) return accelerated;
    }

    return comparePure(a, b, dimensions);
  }

  /// Zero-inner-loop-allocation 2-row O(M) DTW implementation with precomputed
  /// inverse vector norms.
  static TemporalSimilarityScore comparePure(
    List<TemporalAnalysisSegment> a,
    List<TemporalAnalysisSegment> b,
    int dimensions,
  ) {
    final aLen = a.length;
    final bLen = b.length;
    final invNormA = _precomputeInvNorms(a, dimensions);
    final invNormB = _precomputeInvNorms(b, dimensions);

    final cols = bLen + 1;
    var prevCost = Float64List(cols)..fillRange(0, cols, double.infinity);
    var currCost = Float64List(cols)..fillRange(0, cols, double.infinity);
    var prevSteps = Int32List(cols);
    var currSteps = Int32List(cols);
    prevCost[0] = 0.0;

    for (var i = 1; i <= aLen; i++) {
      currCost[0] = double.infinity;
      currSteps[0] = 0;
      final aVec = a[i - 1].vector;
      final ia = invNormA[i - 1];

      for (var j = 1; j <= bLen; j++) {
        final bVec = b[j - 1].vector;
        var dot = 0.0;
        for (var k = 0; k < dimensions; k++) {
          dot += aVec[k] * bVec[k];
        }
        final cos = (dot * ia * invNormB[j - 1]).clamp(-1.0, 1.0);

        // Exact tie-breaking order matching [(i-1, j), (i, j-1), (i-1, j-1)]:
        var bestCost = prevCost[j];
        var bestSteps = prevSteps[j];

        final leftCost = currCost[j - 1];
        if (leftCost < bestCost) {
          bestCost = leftCost;
          bestSteps = currSteps[j - 1];
        }

        final diagCost = prevCost[j - 1];
        if (diagCost < bestCost) {
          bestCost = diagCost;
          bestSteps = prevSteps[j - 1];
        }

        currCost[j] = bestCost + (1.0 - cos);
        currSteps[j] = bestSteps + 1;
      }

      final tmpCost = prevCost;
      prevCost = currCost;
      currCost = tmpCost;

      final tmpSteps = prevSteps;
      prevSteps = currSteps;
      currSteps = tmpSteps;
    }

    final rawDistance = prevCost[bLen] / prevSteps[bLen];
    return TemporalSimilarityScore(
      rawDistance: rawDistance,
      rankingScore: 1.0 / (1.0 + rawDistance),
    );
  }

  static Float64List _precomputeInvNorms(
    List<TemporalAnalysisSegment> segments,
    int dimensions,
  ) {
    final out = Float64List(segments.length);
    for (var idx = 0; idx < segments.length; idx++) {
      final vec = segments[idx].vector;
      if (vec.length != dimensions) {
        throw ArgumentError('Vectors must be non-empty and equal-dimensional');
      }
      var normSq = 0.0;
      for (var k = 0; k < dimensions; k++) {
        final v = vec[k];
        if (!v.isFinite) {
          throw ArgumentError('Vectors must contain finite values');
        }
        normSq += v * v;
      }
      if (normSq == 0.0) {
        throw ArgumentError('Cosine is undefined for a zero vector');
      }
      out[idx] = 1.0 / math.sqrt(normSq);
    }
    return out;
  }
}
