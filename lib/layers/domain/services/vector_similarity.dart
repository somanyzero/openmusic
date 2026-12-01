import 'dart:math' as math;

import 'temporal_aligned_similarity.dart';

/// Optional native SIMD accelerator (e.g. `OwlsonicNativeBridge` backed by
/// `libowlsonic_rs`) registered by `lib/core/` at startup. Keeps the domain
/// layer free of `dart:ffi` and `dart:io` dependencies.
abstract interface class VectorMathAccelerator {
  double? tryCosine(List<double> a, List<double> b);

  TemporalSimilarityScore? tryTemporalDtw(
    List<List<double>> a,
    List<List<double>> b,
    int dimensions,
  );

  List<double>? tryScoreCandidatesBatch(
    List<double> profile,
    List<List<double>> candidates,
    int dimensions,
  );
}

class VectorSimilarity {
  const VectorSimilarity._();

  static VectorMathAccelerator? accelerator;

  static double cosine(List<double> a, List<double> b) {
    final len = a.length;
    if (len == 0 || len != b.length) {
      throw ArgumentError('Vectors must be non-empty and equal-dimensional');
    }
    if (len >= 64) {
      final accelerated = accelerator?.tryCosine(a, b);
      if (accelerated != null) return accelerated;
    }
    return cosinePure(a, b);
  }

  static double cosinePure(List<double> a, List<double> b) {
    final len = a.length;
    if (len == 0 || len != b.length) {
      throw ArgumentError('Vectors must be non-empty and equal-dimensional');
    }
    var dot = 0.0;
    var normA = 0.0;
    var normB = 0.0;
    for (var index = 0; index < len; index++) {
      final av = a[index];
      final bv = b[index];
      if (!av.isFinite || !bv.isFinite) {
        throw ArgumentError('Vectors must contain finite values');
      }
      dot += av * bv;
      normA += av * av;
      normB += bv * bv;
    }
    if (normA == 0 || normB == 0) {
      throw ArgumentError('Cosine is undefined for a zero vector');
    }
    return (dot / (math.sqrt(normA) * math.sqrt(normB))).clamp(-1.0, 1.0);
  }
}
