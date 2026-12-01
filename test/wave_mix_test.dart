import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/recommendation/wave_candidate_source.dart';
import 'package:owlsonic/core/services/recommendation/wave_mix.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';

import 'support/fake_owlsonic_backend.dart';

ServerWaveCandidate cand(
  String id, {
  List<double> embedding = const [1, 0],
  String model = 'clap',
  String version = 'v1',
  WaveRefKind kind = WaveRefKind.sharedAsset,
  WaveAvailability availability = WaveAvailability.sharedReady,
  bool hint = true,
}) => ServerWaveCandidate(
  kind: kind,
  id: id,
  title: id,
  artists: const ['a'],
  durationMs: 1000,
  hasArtwork: false,
  availability: availability,
  analysis: ServerCandidateAnalysis(
    embedding: embedding,
    embeddingDimension: embedding.length,
    analysisVersion: 1,
    embeddingModel: model,
    embeddingVersion: version,
    valence: 0,
    arousal: 0,
    emotionVersion: 'e',
  ),
  providerHint: hint ? (provider: 'youtube', providerTrackId: id) : null,
);

void main() {
  group('mixWave', () {
    final saved = ['s1', 's2', 's3', 's4', 's5', 's6'];
    final fresh = ['n1', 'n2', 'n3', 'n4', 'n5', 'n6'];

    test('MY LIBRARY: only saved, never a new item', () {
      final mix = mixWave(
        mode: WaveMixMode.myLibrary,
        saved: saved,
        fresh: fresh,
        count: 4,
      );
      expect(mix.items, ['s1', 's2', 's3', 's4']);
    });

    test('DISCOVER: only new; none available means empty, not saved items', () {
      expect(
        mixWave(
          mode: WaveMixMode.discover,
          saved: saved,
          fresh: fresh,
          count: 3,
        ).items,
        ['n1', 'n2', 'n3'],
      );
      expect(
        mixWave(
          mode: WaveMixMode.discover,
          saved: saved,
          fresh: const <String>[],
          count: 3,
        ).items,
        isEmpty,
      );
    });

    test('BALANCED: about half and half, every prefix balanced', () {
      final mix = mixWave(
        mode: WaveMixMode.balanced,
        saved: saved,
        fresh: fresh,
        count: 6,
      );
      expect(mix.items, ['s1', 'n1', 's2', 'n2', 's3', 'n3']);
      expect(mix.shortOfNew, isFalse);
      for (var n = 2; n <= 6; n += 2) {
        final prefix = mix.items.take(n);
        expect(prefix.where((e) => e.startsWith('n')).length, n ~/ 2);
      }
    });

    test(
      'BALANCED with nothing new (offline) keeps the music going from the Library',
      () {
        final mix = mixWave(
          mode: WaveMixMode.balanced,
          saved: saved,
          fresh: const <String>[],
          count: 4,
        );
        expect(mix.items, ['s1', 's2', 's3', 's4']);
        expect(mix.shortOfNew, isTrue);
      },
    );

    test('BALANCED with nothing saved still plays new items', () {
      final mix = mixWave(
        mode: WaveMixMode.balanced,
        saved: const <String>[],
        fresh: fresh,
        count: 4,
      );
      expect(mix.items, ['n1', 'n2', 'n3', 'n4']);
    });

    test('short sources and zero counts are handled', () {
      expect(
        mixWave(
          mode: WaveMixMode.balanced,
          saved: ['s1'],
          fresh: ['n1'],
          count: 10,
        ).items,
        ['s1', 'n1'],
      );
      expect(
        mixWave(
          mode: WaveMixMode.balanced,
          saved: saved,
          fresh: fresh,
          count: 0,
        ).items,
        isEmpty,
      );
    });

    test('an odd count gives the extra slot to a saved item', () {
      expect(
        mixWave(
          mode: WaveMixMode.balanced,
          saved: saved,
          fresh: fresh,
          count: 5,
        ).items,
        ['s1', 'n1', 's2', 'n2', 's3'],
      );
    });
  });

  group('rankCandidates', () {
    test('orders comparable candidates by similarity to the profile', () {
      final ranked = rankCandidates(
        [
          cand('far', embedding: [0, 1]),
          cand('near', embedding: [1, 0.1]),
          cand('mid', embedding: [1, 1]),
        ],
        profile: [1, 0],
        model: 'clap',
        version: 'v1',
      );
      expect(ranked.map((c) => c.id), ['near', 'mid', 'far']);
    });

    test('a candidate from another model or dimension is never compared', () {
      final ranked = rankCandidates(
        [
          cand('other-model', model: 'x'),
          cand('wrong-dim', embedding: [1, 0, 0]),
          cand('ok', embedding: [1, 0]),
        ],
        profile: [1, 0],
        model: 'clap',
        version: 'v1',
      );
      expect(ranked.map((c) => c.id), ['ok', 'other-model', 'wrong-dim']);
    });

    test('no profile keeps the server order', () {
      final input = [cand('b'), cand('a')];
      expect(
        rankCandidates(
          input,
          profile: null,
          model: null,
          version: null,
        ).map((c) => c.id),
        ['b', 'a'],
      );
    });

    test('a zero vector scores worst instead of crashing', () {
      final ranked = rankCandidates(
        [
          cand('zero', embedding: [0, 0]),
          cand('ok', embedding: [1, 0]),
        ],
        profile: [1, 0],
        model: 'clap',
        version: 'v1',
      );
      expect(ranked.first.id, 'ok');
    });
  });

  group('playability of a candidate', () {
    test(
      'a ready shared asset plays without saving, with or without a provider identity',
      () {
        expect(canPlayCandidateNow(cand('a')), isTrue);
        expect(canPlayCandidateNow(cand('a', hint: false)), isTrue);
        expect(
          canPlayCandidateNow(
            cand(
              't',
              kind: WaveRefKind.track,
              availability: WaveAvailability.cloudMemberAddable,
            ),
          ),
          isFalse,
          reason: 'a catalog Track must be added to the Library first',
        );
      },
    );
  });

  group('WaveCandidateSource', () {
    late FakeCloud cloud;
    late AccountScope scope;
    late WaveCandidateSource source;
    var enabled = true;

    Map<String, Object?> item(String id) => {
      'item_ref': {
        'kind': 'shared_asset',
        'id': '018f2c3a-0000-7000-8000-${id.padLeft(12, '0')}',
      },
      'title': 't$id',
      'artists': ['a'],
      'duration_ms': 1000,
      'has_artwork': false,
      'availability': 'shared_ready',
      'catalog_track_id': null,
      'provider_hint': {'provider': 'youtube', 'provider_track_id': id},
      'analysis': {
        'embedding': [1.0, 0.0],
        'embedding_dimension': 2,
        'analysis_version': 1,
        'embedding_model': 'clap',
        'embedding_version': 'v1',
        'valence': 0.0,
        'arousal': 0.0,
        'emotion_version': 'e',
      },
    };

    Map<String, Object?> page(List<String> ids, {String? next}) => {
      'items': [for (final id in ids) item(id)],
      'next_cursor': next,
      'has_more': next != null,
    };

    setUp(() async {
      enabled = true;
      cloud = FakeCloud(initialTokens: tokens());
      await cloud.session.restore();
      scope = AccountScope()..change('acc-a');
      source = WaveCandidateSource(
        api: OwlSonic2Api(cloud.client),
        scope: scope,
        isEnabled: () => enabled,
        pageSize: 2,
      );
    });

    test(
      'pages with the server cursor and hands each candidate out once',
      () async {
        cloud.backend.on('GET /v1/wave/candidates', (r) {
          return switch (r.query['cursor']) {
            null => FakeReply(200, page(['1', '2'], next: 'c1')),
            'c1' => FakeReply(200, page(['2', '3'], next: null)),
            _ => FakeReply.error(400, 'INVALID_WAVE_CURSOR'),
          };
        });
        final first = await source.take(3);
        expect(first.map((c) => c.providerHint!.providerTrackId), [
          '1',
          '2',
          '3',
        ]);
        expect(await source.take(3), isEmpty, reason: 'exhausted');
        expect(
          cloud.backend
              .to('GET /v1/wave/candidates')
              .map((r) => r.query['cursor']),
          [null, 'c1'],
        );
      },
    );

    test('a rejected cursor restarts from the first page', () async {
      var round = 0;
      cloud.backend.on('GET /v1/wave/candidates', (r) {
        if (r.query['cursor'] == null) {
          return FakeReply(200, page([(++round).toString()], next: 'dead'));
        }
        return FakeReply.error(400, 'INVALID_WAVE_CURSOR');
      });
      final got = await source.take(2);
      expect(got, hasLength(2));
    });

    test('feature off or signed out: nothing is requested', () async {
      enabled = false;
      expect(await source.take(5), isEmpty);
      enabled = true;
      scope.change(null);
      expect(await source.take(5), isEmpty);
      expect(cloud.backend.requests, isEmpty);
    });

    test('server trouble returns what is there and does not throw', () async {
      cloud.backend.on(
        'GET /v1/wave/candidates',
        (_) => FakeReply.error(503, 'SERVICE_UNAVAILABLE', retryable: true),
      );
      expect(await source.take(5), isEmpty);
    });

    test('an account switch drops the pool', () async {
      cloud.backend.on(
        'GET /v1/wave/candidates',
        (_) => FakeReply(200, page(['1', '2'], next: 'c')),
      );
      await source.take(1); // pool keeps '2'
      scope.change('acc-b');
      cloud.backend.on(
        'GET /v1/wave/candidates',
        (_) => FakeReply(200, page(['9'], next: null)),
      );
      final got = await source.take(5);
      expect(got.map((c) => c.providerHint!.providerTrackId), ['9']);
    });

    test(
      'a new Wave is offered what the previous one already used; the same Wave is not',
      () async {
        cloud.backend.on(
          'GET /v1/wave/candidates',
          (_) => FakeReply(200, page(['1', '2'], next: null)),
        );
        source.beginSession('wave-1');
        final first = await source.take(5);
        expect(first, hasLength(2));
        source.beginSession('wave-1'); // the same Wave asks for more
        expect(await source.take(5), isEmpty, reason: 'nothing offered twice');

        source.beginSession('wave-2'); // the user starts another Wave
        expect(await source.take(5), hasLength(2));
      },
    );
  });
}
