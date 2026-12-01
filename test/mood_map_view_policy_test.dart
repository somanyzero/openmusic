import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/layers/presentation/features/mood_map/logic/mood_map_view_policy.dart';

void main() {
  test('artwork fades in only at close zoom levels', () {
    expect(MoodMapViewPolicy.artworkOpacity(3), 0);
    expect(MoodMapViewPolicy.artworkOpacity(3.5), closeTo(0.5, 0.001));
    expect(MoodMapViewPolicy.artworkOpacity(4), 1);
  });

  test('artwork selection uses the viewport instead of the first tracks', () {
    final entries = List<int>.generate(200, (index) => index);

    final selected = MoodMapViewPolicy.selectVisible(
      entries: entries,
      viewport: const Rect.fromLTWH(0, 0, 100, 100),
      positionOf: (entry) => entry < 150
          ? const Offset(-100, -100)
          : Offset((entry - 150).toDouble(), 50),
      isPrioritized: (entry) => entry == 175,
      limit: 5,
    );

    expect(selected, hasLength(5));
    expect(selected.first, 175);
    expect(selected, everyElement(greaterThanOrEqualTo(150)));
  });

  test('artwork selection respects its rendering cap', () {
    final selected = MoodMapViewPolicy.selectVisible(
      entries: List<int>.generate(500, (index) => index),
      viewport: const Rect.fromLTWH(0, 0, 100, 100),
      positionOf: (_) => const Offset(50, 50),
      isPrioritized: (_) => false,
    );

    expect(selected, hasLength(MoodMapViewPolicy.maxArtworkMarkers));
  });

  test('selectSpacedVisible declutters overlapping entries and counts hidden', () {
    // 50 tracks piled at (50, 50) + 1 separated track at (150, 50).
    final entries = List<int>.generate(51, (index) => index);
    final clusters = MoodMapViewPolicy.selectSpacedVisible(
      entries: entries,
      viewport: const Rect.fromLTWH(0, 0, 200, 200),
      positionOf: (i) => i == 50 ? const Offset(150, 50) : const Offset(50, 50),
      isPrioritized: (i) => i == 7,
      minSceneSpacing: 36,
    );

    expect(clusters, hasLength(2));
    expect(clusters.first.primary, 7);
    expect(clusters.first.hiddenCount, 49);
    expect(clusters.last.primary, 50);
    expect(clusters.last.hiddenCount, 0);
  });

  test('computeAutoFitMatrix zooms into a concentrated track cloud', () {
    final cloud = List<Offset>.generate(
      40,
      (i) => Offset(260 + (i % 8) * 10.0, 200 + (i ~/ 8) * 12.0),
    );
    const canvasSize = Size(500, 500);
    expect(MoodMapViewPolicy.shouldAutoFitOnOpen(cloud, canvasSize), isTrue);

    final matrix = MoodMapViewPolicy.computeAutoFitMatrix(
      points: cloud,
      canvasSize: canvasSize,
    );
    final scale = matrix.getMaxScaleOnAxis();
    expect(scale, greaterThan(1.5));
    expect(scale, lessThanOrEqualTo(4.2));
  });
}
