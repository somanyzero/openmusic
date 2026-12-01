import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/recommendation/unsaved_wave_source.dart';
import 'package:owlsonic/core/services/recommendation/wave_candidate_source.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/shared_playable/shared_playable_snapshot_store.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/entities/track_embedding.dart';
import 'package:owlsonic/layers/domain/entities/wave_session.dart';
import 'package:owlsonic/layers/domain/repositories/track_embedding_repository.dart';

import 'support/fake_owlsonic_backend.dart';

String uuid(String n) => '018f2c3a-0000-7000-8000-${n.padLeft(12, '0')}';
String sid(String n) => 'shared:${uuid(n)}';

Map<String, Object?> cand(
  String id,
  List<double> v, {
  bool hint = true,
  String kind = 'shared_asset',
  String availability = 'shared_ready',
}) => {
  'item_ref': {'kind': kind, 'id': uuid(id)},
  'title': 'T$id',
  'artists': ['A'],
  'duration_ms': 1000,
  'has_artwork': false,
  'availability': availability,
  'catalog_track_id': null,
  'provider_hint': hint
      ? {'provider': 'youtube', 'provider_track_id': id}
      : null,
  'analysis': {
    'embedding': v,
    'embedding_dimension': v.length,
    'analysis_version': 1,
    'embedding_model': 'clap',
    'embedding_version': 'v1',
    'valence': 0.0,
    'arousal': 0.0,
    'emotion_version': 'e',
  },
};

class _Embeddings implements TrackEmbeddingRepository {
  _Embeddings(this.byTrack);
  final Map<String, List<TrackEmbedding>> byTrack;
  @override
  Future<List<TrackEmbedding>> getForTrack(String id) async =>
      byTrack[id] ?? const [];
  @override
  dynamic noSuchMethod(Invocation i) => throw UnimplementedError();
}

TrackEmbedding emb(
  String id,
  List<double> v, {
  String model = 'clap',
  String version = 'v1',
}) => TrackEmbedding(
  trackId: id,
  modality: TrackEmbeddingModality.audio,
  modelId: model,
  modelVersion: version,
  provider: TrackEmbeddingProvider.server,
  dimensions: v.length,
  vector: v,
  createdAt: DateTime.utc(2026),
);

void main() {
  late FakeCloud cloud;
  late AppDatabase db;
  late AccountScope scope;
  late SharedPlayableSnapshotStore snapshots;
  late ServerUnsavedWaveSource source;
  var enabled = true;
  var embeddings = <String, List<TrackEmbedding>>{};
  final session = WaveSession.startTrack(
    trackId: 'seed',
    startedAt: DateTime.utc(2026),
  );

  void serve(List<Map<String, Object?>> items) => cloud.backend.on(
    'GET /v1/wave/candidates',
    (_) => FakeReply(200, {
      'items': items,
      'next_cursor': null,
      'has_more': false,
    }),
  );

  setUp(() async {
    enabled = true;
    embeddings = {};
    cloud = FakeCloud(initialTokens: tokens());
    await cloud.session.restore();
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    scope = AccountScope()..change('acc');
    snapshots = SharedPlayableSnapshotStore(db);
    source = ServerUnsavedWaveSource(
      candidates: WaveCandidateSource(
        api: OwlSonic2Api(cloud.client),
        scope: scope,
        isEnabled: () => enabled,
      ),
      snapshots: snapshots,
      embeddings: _Embeddings(embeddings),
    );
  });

  test(
    'returns queue items addressed by asset id, with no Track row',
    () async {
      serve([
        cand('1', [1, 0]),
      ]);
      final got = await source.take(3, session: session, exclude: {});
      expect(got.single.track.id, sid('1'));
      expect(got.single.track.filePath, isNull);
      expect(got.single.track.sharedAssetRef!.assetId, uuid('1'));
      expect(await db.select(db.trackTable).get(), isEmpty);
      final saved = (await snapshots.loadMany([sid('1')])).values.single;
      expect(saved.isAsset, isTrue);
      expect(saved.title, 'T1');
    },
  );

  test(
    'a shared asset without a provider identity is playable; a catalog Track is not',
    () async {
      serve([
        cand('nohint', [1, 0], hint: false),
        cand(
          'catalog',
          [1, 0],
          kind: 'track',
          availability: 'cloud_member_addable',
        ),
        cand('ok', [1, 0]),
      ]);
      final got = await source.take(5, session: session, exclude: {});
      expect(got.map((c) => c.track.id), [sid('nohint'), sid('ok')]);
    },
  );

  test(
    'assets are played by their own id: no availability call is made',
    () async {
      serve([
        cand('1', [1, 0]),
      ]);
      await source.take(3, session: session, exclude: {});
      expect(cloud.backend.to('POST /v1/playback/availability'), isEmpty);
    },
  );

  test('already queued or recently played items are excluded', () async {
    serve([
      cand('1', [1, 0]),
      cand('2', [1, 0]),
    ]);
    final got = await source.take(5, session: session, exclude: {sid('1')});
    expect(got.map((c) => c.track.id), [sid('2')]);
  });

  test('ranks by taste where the analysis is comparable', () async {
    embeddings['seed'] = [
      emb('seed', [1, 0]),
    ];
    serve([
      cand('far', [0, 1]),
      cand('near', [1, 0.05]),
    ]);
    final got = await source.take(5, session: session, exclude: {});
    expect(got.map((c) => c.track.id), [sid('near'), sid('far')]);
    expect(got.first.similarity, greaterThan(got.last.similarity!));
  });

  test(
    'an incompatible local model never ranks, and no similarity is invented',
    () async {
      embeddings['seed'] = [
        emb('seed', [1, 0], model: 'other'),
      ];
      serve([
        cand('a', [0, 1]),
        cand('b', [1, 0]),
      ]);
      final got = await source.take(5, session: session, exclude: {});
      expect(got.map((c) => c.track.id), [sid('a'), sid('b')]);
      expect(got.every((c) => c.similarity == null), isTrue);
    },
  );

  test('feature off or signed out: nothing, and no request', () async {
    enabled = false;
    expect(source.isAvailable, isFalse);
    expect(await source.take(3, session: session, exclude: {}), isEmpty);
    expect(cloud.backend.requests, isEmpty);
  });
}
