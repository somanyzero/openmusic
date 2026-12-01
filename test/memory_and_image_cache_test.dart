import 'dart:io';
import 'dart:typed_data';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/layers/data/converters/float32_vector_codec.dart';
import 'package:owlsonic/layers/domain/entities/music_analysis.dart';
import 'package:owlsonic/layers/domain/entities/track_embedding.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/cached_image.dart';

void main() {
  group('CachedImage Retina-bounded bitmap decoding', () {
    testWidgets(
      'applies Retina-scaled memCacheWidth and maxWidthDiskCache to network artwork',
      (tester) async {
        await tester.pumpWidget(
          const MediaQuery(
            data: MediaQueryData(devicePixelRatio: 2.0),
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: CachedImage(
                url: 'https://example.com/cover.jpg',
                size: 48,
              ),
            ),
          ),
        );

        final netImage = tester.widget<CachedNetworkImage>(
          find.byType(CachedNetworkImage),
        );
        expect(netImage.memCacheWidth, 96);
        expect(netImage.maxWidthDiskCache, 1024);
      },
    );

    testWidgets(
      'applies cacheWidth to local file artwork and safely clamps infinite layout widths',
      (tester) async {
        late String filePath;
        late Directory dir;
        await tester.runAsync(() async {
          dir = await Directory.systemTemp.createTemp('cached_img_test_');
          filePath = '${dir.path}/art.png';
          await File(filePath).writeAsBytes(const <int>[
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, // PNG sig
          ]);
        });
        addTearDown(() async {
          PaintingBinding.instance.imageCache.clear();
          PaintingBinding.instance.imageCache.clearLiveImages();
          await tester.runAsync(() => dir.delete(recursive: true));
        });

        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(devicePixelRatio: 3.0),
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: SizedBox(
                width: 300,
                height: 200,
                child: CachedImage(
                  filePath: filePath,
                  size: 56,
                  width: double.infinity,
                  height: 200,
                ),
              ),
            ),
          ),
        );

        final image = tester.widget<Image>(find.byType(Image));
        final resize = image.image as ResizeImage;
        // 200 logical height * 3.0 DPR = 600 px (clamped cleanly within [64, 1024]).
        expect(resize.width, 600);

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  });

  group('Unboxed typed-data embedding memory layout', () {
    test(
      'Float32VectorCodec.decode returns unmodifiable Float32List preserved by TrackEmbedding and TemporalAnalysisSegment',
      () {
        final encoded = Float32VectorCodec.encode(const [0.25, -0.5, 1.0, 0.0]);
        final decoded = Float32VectorCodec.decode(encoded, dimensions: 4);

        expect(decoded, isA<Float32List>());
        expect(decoded, [0.25, -0.5, 1.0, 0.0]);
        expect(() => decoded[0] = 9.0, throwsUnsupportedError);

        final embedding = TrackEmbedding(
          trackId: 't1',
          modality: TrackEmbeddingModality.audio,
          modelId: 'm1',
          modelVersion: 'v1',
          provider: TrackEmbeddingProvider.server,
          audioRevision: 1,
          dimensions: 4,
          vector: decoded,
          createdAt: DateTime.utc(2026),
        );
        expect(embedding.vector, isA<Float32List>());
        expect(() => embedding.vector[0] = 9.0, throwsUnsupportedError);

        final segment = TemporalAnalysisSegment(
          index: 0,
          startMs: 0,
          endMs: 1000,
          dimensions: 4,
          vector: decoded,
        );
        expect(segment.vector, isA<Float32List>());
        expect(() => segment.vector[0] = 9.0, throwsUnsupportedError);

        // Plain List<double> inputs become unmodifiable unboxed Float64List
        // while keeping exact 64-bit IEEE-754 equality.
        final f64Embedding = TrackEmbedding(
          trackId: 't2',
          modality: TrackEmbeddingModality.audio,
          modelId: 'm1',
          modelVersion: 'v1',
          provider: TrackEmbeddingProvider.server,
          audioRevision: 1,
          dimensions: 3,
          vector: const [0.1, 0.2, 0.3],
          createdAt: DateTime.utc(2026),
        );
        expect(f64Embedding.vector, isA<Float64List>());
        expect(f64Embedding.vector, const [0.1, 0.2, 0.3]);
        expect(() => f64Embedding.vector[0] = 9.0, throwsUnsupportedError);
      },
    );
  });
}
