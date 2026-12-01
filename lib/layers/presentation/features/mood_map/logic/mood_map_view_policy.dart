import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/widgets.dart' show Matrix4;

/// A spatially decluttered marker on the Mood Map canvas.
///
/// [primary] is the representative entry rendered at [position]; [hiddenCount]
/// counts nearby entries collapsed underneath it at the current zoom level.
final class ClusteredMarker<T> {
  const ClusteredMarker({
    required this.primary,
    required this.position,
    required this.hiddenCount,
  });

  final T primary;
  final Offset position;
  final int hiddenCount;
}

abstract final class MoodMapViewPolicy {
  static const double maxScale = 8;
  static const double artworkRevealScale = 3.25;
  static const double artworkFullScale = 3.75;
  static const double artworkMarkerScreenSize = 40;
  static const double compactArtworkScreenSize = 34;
  static const double minArtworkScreenSpacing = 38;
  static const int maxArtworkMarkers = 120;

  static double artworkOpacity(double scale) =>
      ((scale - artworkRevealScale) / (artworkFullScale - artworkRevealScale))
          .clamp(0.0, 1.0);

  static List<T> selectVisible<T>({
    required Iterable<T> entries,
    required Rect viewport,
    required Offset Function(T entry) positionOf,
    required bool Function(T entry) isPrioritized,
    int limit = maxArtworkMarkers,
  }) {
    if (limit <= 0) return const [];

    final visible = entries
        .where((entry) => viewport.contains(positionOf(entry)))
        .toList(growable: false);
    final center = viewport.center;
    visible.sort((a, b) {
      final priority = (isPrioritized(b) ? 1 : 0) - (isPrioritized(a) ? 1 : 0);
      if (priority != 0) return priority;
      return (positionOf(a) - center).distanceSquared.compareTo(
        (positionOf(b) - center).distanceSquared,
      );
    });
    return visible.take(limit).toList(growable: false);
  }

  /// Selects non-overlapping artwork markers inside [viewport] with at least
  /// [minSceneSpacing] scene-units between any two rendered markers.
  ///
  /// Entries that fall within [minSceneSpacing] of an already-accepted marker
  /// increment that marker's [ClusteredMarker.hiddenCount] instead of stacking
  /// on top of it.
  static List<ClusteredMarker<T>> selectSpacedVisible<T>({
    required Iterable<T> entries,
    required Rect viewport,
    required Offset Function(T entry) positionOf,
    required bool Function(T entry) isPrioritized,
    required double minSceneSpacing,
    int limit = maxArtworkMarkers,
  }) {
    if (limit <= 0) return const [];

    final candidates = <({T entry, Offset pos, bool prioritized})>[];
    for (final entry in entries) {
      final pos = positionOf(entry);
      if (!viewport.contains(pos)) continue;
      candidates.add((
        entry: entry,
        pos: pos,
        prioritized: isPrioritized(entry),
      ));
    }
    if (candidates.isEmpty) return const [];

    final center = viewport.center;
    candidates.sort((a, b) {
      final priority = (b.prioritized ? 1 : 0) - (a.prioritized ? 1 : 0);
      if (priority != 0) return priority;
      return (a.pos - center).distanceSquared.compareTo(
        (b.pos - center).distanceSquared,
      );
    });

    final spacingSq = minSceneSpacing <= 0
        ? 0.0
        : minSceneSpacing * minSceneSpacing;
    final acceptedEntries = <T>[];
    final acceptedPositions = <Offset>[];
    final hiddenCounts = <int>[];

    for (final candidate in candidates) {
      var nearestIdx = -1;
      var nearestDistSq = double.infinity;
      if (spacingSq > 0) {
        for (var i = 0; i < acceptedPositions.length; i++) {
          final distSq = (candidate.pos - acceptedPositions[i]).distanceSquared;
          if (distSq < spacingSq && distSq < nearestDistSq) {
            nearestDistSq = distSq;
            nearestIdx = i;
          }
        }
      }
      if (nearestIdx != -1) {
        hiddenCounts[nearestIdx]++;
        continue;
      }
      if (acceptedEntries.length >= limit) continue;
      acceptedEntries.add(candidate.entry);
      acceptedPositions.add(candidate.pos);
      hiddenCounts.add(0);
    }

    return List<ClusteredMarker<T>>.generate(
      acceptedEntries.length,
      (i) => ClusteredMarker<T>(
        primary: acceptedEntries[i],
        position: acceptedPositions[i],
        hiddenCount: hiddenCounts[i],
      ),
      growable: false,
    );
  }

  /// Returns true when the track cloud is large enough and concentrated enough
  /// that auto-fitting on first open materially improves readability.
  static bool shouldAutoFitOnOpen(List<Offset> points, Size canvasSize) {
    if (points.length < 12 || canvasSize.width <= 0 || canvasSize.height <= 0) {
      return false;
    }
    final bounds = _percentileBounds(points);
    final widthRatio = bounds.width / canvasSize.width;
    final heightRatio = bounds.height / canvasSize.height;
    return math.max(widthRatio, heightRatio) < 0.62;
  }

  /// Computes a clamped [InteractiveViewer] transform matrix that frames the
  /// 5th–95th percentile bounding box of [points] inside [canvasSize].
  static Matrix4 computeAutoFitMatrix({
    required List<Offset> points,
    required Size canvasSize,
    double minScale = 1.0,
    double maxAutoScale = 4.2,
    double paddingFraction = 0.16,
  }) {
    if (points.isEmpty || canvasSize.width <= 0 || canvasSize.height <= 0) {
      return Matrix4.identity();
    }
    final bounds = _percentileBounds(points);
    final usableW = canvasSize.width * (1 - paddingFraction * 2);
    final usableH = canvasSize.height * (1 - paddingFraction * 2);
    final spanW = math.max(bounds.width, canvasSize.width * 0.14);
    final spanH = math.max(bounds.height, canvasSize.height * 0.14);
    final targetScale = math
        .min(usableW / spanW, usableH / spanH)
        .clamp(minScale, maxAutoScale);
    return matrixCenteredOn(
      sceneCenter: bounds.center,
      scale: targetScale,
      canvasSize: canvasSize,
    );
  }

  /// Builds a clamped [InteractiveViewer] matrix centered on [sceneCenter] at
  /// [scale].
  static Matrix4 matrixCenteredOn({
    required Offset sceneCenter,
    required double scale,
    required Size canvasSize,
  }) {
    final s = scale.clamp(1.0, maxScale);
    final minTx = canvasSize.width * (1 - s);
    final minTy = canvasSize.height * (1 - s);
    final tx = (canvasSize.width / 2 - sceneCenter.dx * s).clamp(minTx, 0.0);
    final ty = (canvasSize.height / 2 - sceneCenter.dy * s).clamp(minTy, 0.0);
    final matrix = Matrix4.identity();
    matrix.storage[0] = s;
    matrix.storage[5] = s;
    matrix.storage[12] = tx;
    matrix.storage[13] = ty;
    return matrix;
  }

  static Rect _percentileBounds(List<Offset> points) {
    final xs = points.map((p) => p.dx).toList()..sort();
    final ys = points.map((p) => p.dy).toList()..sort();
    final n = points.length;
    final lo = n >= 20 ? (n * 0.04).floor() : 0;
    final hi = n >= 20 ? (n * 0.96).ceil().clamp(lo, n - 1) : n - 1;
    return Rect.fromLTRB(xs[lo], ys[lo], xs[hi], ys[hi]);
  }
}
