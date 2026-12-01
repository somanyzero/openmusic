import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/playback/owlsonic_shared_gateway.dart';
import 'package:owlsonic/core/services/playback/shared_source_resolver.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';

import 'support/fake_owlsonic_backend.dart';

const _asset = '018f2c3a-0000-7000-8000-000000000001';

Map<String, Object?> _available() => {
  'status': 'AVAILABLE',
  'asset_id': _asset,
  'stream': {
    'url': 'https://s3.example.com/a.m4a?sig=secret',
    'expires_at': '2099-01-01T00:00:00Z',
    'expires_in': 900,
    'accept_ranges': true,
    'mime_type': 'audio/mp4',
    'content_length': 1000,
    'duration_ms': 214000,
    'format': 'm4a',
  },
  'fallback': null,
  'reason': null,
  'retry_after_seconds': null,
};

void main() {
  const ref = ProviderRef('youtube', 'abc');
  late FakeCloud cloud;
  late OwlSonicSharedGateway gateway;
  var enabled = true;
  var routeNotFound = 0;

  setUp(() async {
    enabled = true;
    routeNotFound = 0;
    cloud = FakeCloud(initialTokens: tokens());
    await cloud.session.restore();
    gateway = OwlSonicSharedGateway(
      OwlSonic2Api(cloud.client),
      supportedContainers: const ['mp3', 'm4a'],
      isEnabled: () => enabled,
      onRouteNotFound: () => routeNotFound++,
    );
  });

  void reply(FakeReply Function() make) =>
      cloud.backend.on('POST /v1/playback/resolve', (_) => make());

  test('AVAILABLE becomes a stream with its asset and length', () async {
    reply(() => FakeReply(200, _available()));
    final stream = (await gateway.resolve(ref))!;
    expect(stream.assetId, _asset);
    expect(stream.contentLength, 1000);
    expect(stream.duration, const Duration(milliseconds: 214000));
    expect(stream.toString(), isNot(contains('secret')));
    final body = cloud.backend.to('POST /v1/playback/resolve').single.json;
    expect(body['client'], {
      'supported_containers': ['mp3', 'm4a'],
    });
  });

  test('NOT_FOUND is null: the provider plays', () async {
    reply(
      () => const FakeReply(200, {
        'status': 'NOT_FOUND',
        'fallback': 'ALLOWED',
        'reason': 'NO_ASSET',
      }),
    );
    expect(await gateway.resolve(ref), isNull);
  });

  test('TEMPORARILY_UNAVAILABLE carries the server\'s wait', () async {
    reply(
      () => const FakeReply(200, {
        'status': 'TEMPORARILY_UNAVAILABLE',
        'fallback': 'ALLOWED',
        'retry_after_seconds': 30,
      }),
    );
    await expectLater(
      gateway.resolve(ref),
      throwsA(
        isA<SharedResolveException>()
            .having((e) => e.kind, 'kind', SharedResolveFailureKind.server)
            .having(
              (e) => e.retryAfter,
              'retryAfter',
              const Duration(seconds: 30),
            ),
      ),
    );
  });

  test('404 = route off; the capabilities service is told', () async {
    reply(() => FakeReply.error(404, 'NOT_FOUND'));
    await expectLater(
      gateway.resolve(ref),
      throwsA(
        isA<SharedResolveException>().having(
          (e) => e.kind,
          'kind',
          SharedResolveFailureKind.featureOff,
        ),
      ),
    );
    expect(routeNotFound, 1);
  });

  test('429 keeps Retry-After; 503 and network are plain failures', () async {
    reply(
      () => FakeReply.error(
        429,
        'RATE_LIMITED',
        retryable: true,
        headers: {
          'retry-after': ['9'],
        },
      ),
    );
    await expectLater(
      gateway.resolve(ref),
      throwsA(
        isA<SharedResolveException>()
            .having((e) => e.kind, 'kind', SharedResolveFailureKind.rateLimited)
            .having((e) => e.retryAfter, 'wait', const Duration(seconds: 9)),
      ),
    );
    reply(() => FakeReply.error(503, 'SERVICE_UNAVAILABLE', retryable: true));
    await expectLater(
      gateway.resolve(ref),
      throwsA(
        isA<SharedResolveException>().having(
          (e) => e.kind,
          'kind',
          SharedResolveFailureKind.server,
        ),
      ),
    );
    cloud.backend.offline = true;
    await expectLater(
      gateway.resolve(ref),
      throwsA(
        isA<SharedResolveException>().having(
          (e) => e.kind,
          'kind',
          SharedResolveFailureKind.network,
        ),
      ),
    );
  });

  test(
    'while the server has not enabled shared playback, no request is made',
    () async {
      enabled = false;
      await expectLater(
        gateway.resolve(ref),
        throwsA(isA<SharedResolveException>()),
      );
      expect(cloud.backend.requests, isEmpty);
    },
  );

  test(
    'through the resolver: AVAILABLE plays shared, everything else the provider',
    () async {
      final resolver = SharedSourceResolver(gateway: gateway)..setOwner('acc');
      reply(() => FakeReply(200, _available()));
      expect(await resolver.choose(ref), isA<UseShared>());

      const other = ProviderRef('youtube', 'other');
      reply(() => FakeReply.error(503, 'SERVICE_UNAVAILABLE', retryable: true));
      expect(
        ((await resolver.choose(other)) as UseProvider).reason,
        FallbackReason.failure,
      );
    },
  );

  test('container hints: Apple has no Ogg', () {
    expect(
      defaultSupportedContainers(isApple: true),
      isNot(contains('ogg_vorbis')),
    );
    expect(defaultSupportedContainers(isApple: false), contains('ogg_opus'));
  });
}
