import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/cloud/discover_ranker.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_models.dart';
import 'package:owlsonic/layers/domain/entities/track_embedding.dart';
import 'package:owlsonic/layers/domain/repositories/listening_summary_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_embedding_repository.dart';

class _Listening implements ListeningSummaryRepository {
  List<String> ids = ['recent'];
  @override
  Future<List<String>> getRecentTrackIds({int limit = 20}) async => ids;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Embeddings implements TrackEmbeddingRepository {
  List<TrackEmbedding> values = [];
  @override
  Future<List<TrackEmbedding>> getForTrack(String trackId) async => values;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

DiscoverCandidate candidate(
  String id,
  List<double> vector, {
  String model = 'clap',
}) => DiscoverCandidate(
  trackId: id,
  title: id,
  artistName: 'Artist',
  albumTitle: null,
  albumArtist: null,
  trackNumber: null,
  discNumber: null,
  year: null,
  genres: const [],
  duration: const Duration(minutes: 3),
  hasArtwork: false,
  analysis: CandidateAnalysis(
    embedding: vector,
    embeddingDimension: vector.length,
    embeddingModel: model,
    embeddingVersion: 'v1',
    analysisVersion: 1,
    valence: 0.5,
    arousal: 0.5,
    emotionVersion: 'v1',
  ),
);

void main() {
  test(
    'ranks comparable candidates by recent audio taste, with unmatched last',
    () async {
      final listening = _Listening();
      final embeddings = _Embeddings()
        ..values = [
          TrackEmbedding(
            trackId: 'recent',
            modality: TrackEmbeddingModality.audio,
            modelId: 'clap',
            modelVersion: 'v1',
            provider: TrackEmbeddingProvider.server,
            dimensions: 2,
            vector: const [1, 0],
            createdAt: DateTime.utc(2026),
          ),
        ];
      final ordered =
          await DiscoverRanker(
            listening: listening,
            embeddings: embeddings,
          ).rank([
            candidate('opposite', [-1, 0]),
            candidate('unmatched', [1, 0], model: 'other'),
            candidate('close', [0.8, 0.2]),
          ]);
      expect(ordered.map((item) => item.trackId), [
        'close',
        'opposite',
        'unmatched',
      ]);
    },
  );

  test(
    'preserves server order when recent listening has no audio embedding',
    () async {
      final ordered =
          await DiscoverRanker(
            listening: _Listening(),
            embeddings: _Embeddings(),
          ).rank([
            candidate('first', [0, 1]),
            candidate('second', [1, 0]),
          ]);
      expect(ordered.map((item) => item.trackId), ['first', 'second']);
    },
  );
}
