import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/network/owlsonic/auth_session.dart';
import 'package:owlsonic/core/services/playback/owlsonic_shared_gateway.dart';
import 'package:owlsonic/core/services/playback/shared_source_resolver.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';

import 'support/fake_owlsonic_backend.dart';

const _asset = '018f2c3a-0000-7000-8000-0000000000a5';

Map<String, dynamic> _fx(String name) =>
    jsonDecode(
          File('test/contract/fixtures/$name.json')
              .readAsStringSync()
              .replaceAllMapped(
                RegExp(r'<uuid-(\d+)>'),
                (m) => '018f2c3a-0000-7000-8000-${m[1]!.padLeft(12, '0')}',
              )
              .replaceAll('<timestamp>', '2099-01-01T00:00:00Z')
              .replaceAll(
                RegExp(r'<signed-url[^>]*>'),
                'https://storage.example.com/a?sig=x',
              ),
        )
        as Map<String, dynamic>;

/// HTTP outcomes of the playback routes, per the contract's `x-error-codes`
/// (401 / 422 / 429 / 503; 404 only when the route is off). The business
/// outcomes AVAILABLE / NOT_FOUND / TEMPORARILY_UNAVAILABLE are 200.
void main() {
  late FakeCloud cloud;
  late OwlSonicSharedGateway gateway;
  late SharedSourceResolver resolver;
  var clock = DateTime.utc(2026, 10, 24, 12);
  const assetRoute = 'POST /v1/playback/assets/$_asset/resolve';
  const ref = ProviderRef.asset(_asset);

  setUp(() async {
    clock = DateTime.utc(2026, 10, 24, 12);
    cloud = FakeCloud(initialTokens: tokens());
    await cloud.session.restore();
    gateway = OwlSonicSharedGateway(OwlSonic2Api(cloud.client));
    resolver = SharedSourceResolver(gateway: gateway, now: () => clock)
      ..setOwner('acc-a');
  });

  FakeReply available() =>
      FakeReply(200, _fx('playback_asset_resolve_available'));

  test('401: one refresh, then the call is retried once and plays', () async {
    var n = 0;
    cloud.backend.on(assetRoute, (r) {
      n++;
      return r.bearer == 'access-1'
          ? FakeReply(401, _fx('error_playback_unauthorized'))
          : available();
    });
    cloud.backend.on(
      'POST /v1/auth/refresh',
      (_) => FakeReply(200, credentials(access: 'access-2')),
    );
    expect(await resolver.choose(ref), isA<UseShared>());
    expect(n, 2, reason: 'one rejected call and ONE retry with the new token');
    expect(cloud.backend.to('POST /v1/auth/refresh'), hasLength(1));
  });

  test(
    '401 that cannot be refreshed ends in the provider path, once, without a loop',
    () async {
      cloud.backend.on(
        assetRoute,
        (_) => FakeReply(401, _fx('error_playback_unauthorized')),
      );
      cloud.backend.on(
        'POST /v1/auth/refresh',
        (_) => FakeReply.error(401, 'refresh_revoked'),
      );
      final choice = await resolver.choose(ref);
      expect(choice, isA<UseProvider>());
      expect(cloud.backend.to(assetRoute), hasLength(1));
      expect(cloud.session.status, AuthStatus.signedOut);
      await resolver.choose(ref);
      expect(
        cloud.backend.to(assetRoute),
        hasLength(1),
        reason: 'remembered, not retried at once',
      );
    },
  );

  test(
    '422: not retried and remembered; the provider path is not delayed',
    () async {
      cloud.backend.on(
        assetRoute,
        (_) => FakeReply(422, _fx('error_playback_invalid_asset_id')),
      );
      final choice = await resolver.choose(ref);
      expect(choice, isA<UseProvider>());
      await resolver.choose(ref);
      await resolver.choose(ref);
      expect(cloud.backend.to(assetRoute), hasLength(1));
      clock = clock.add(const Duration(seconds: 30));
      await resolver.choose(ref);
      expect(
        cloud.backend.to(assetRoute),
        hasLength(1),
        reason: 'longer than the transient failure window',
      );
    },
  );

  test(
    '429: Retry-After is respected for EVERY lookup, then it resumes',
    () async {
      var limited = true;
      cloud.backend.on(
        assetRoute,
        (_) => limited
            ? FakeReply(429, _fx('error_playback_rate_limited'), const {
                'retry-after': ['30'],
              })
            : available(),
      );
      const other = ProviderRef.asset('018f2c3a-0000-7000-8000-0000000000b6');
      cloud.backend.on(
        'POST /v1/playback/assets/${other.assetId}/resolve',
        (_) => available(),
      );
      expect(await resolver.choose(ref), isA<UseProvider>());
      expect(
        await resolver.choose(other),
        isA<UseProvider>(),
        reason: 'cooldown covers other items too',
      );
      expect(cloud.backend.to(assetRoute), hasLength(1));
      expect(
        cloud.backend.to('POST /v1/playback/assets/${other.assetId}/resolve'),
        isEmpty,
      );

      limited = false;
      clock = clock.add(const Duration(seconds: 31));
      expect(await resolver.choose(ref), isA<UseShared>());
    },
  );

  test(
    '503: a bounded fallback window, honoring Retry-After, then a new try',
    () async {
      var down = true;
      cloud.backend.on(
        assetRoute,
        (_) => down
            ? FakeReply.error(503, 'SERVICE_UNAVAILABLE', retryable: true)
            : available(),
      );
      expect(await resolver.choose(ref), isA<UseProvider>());
      expect(await resolver.choose(ref), isA<UseProvider>());
      expect(
        cloud.backend.to(assetRoute),
        hasLength(1),
        reason: 'no hammering',
      );
      down = false;
      clock = clock.add(const Duration(seconds: 21));
      expect(await resolver.choose(ref), isA<UseShared>());
    },
  );

  test(
    '404 NOT_FOUND on a gated route means the feature is off, for a long while',
    () async {
      var told = 0;
      gateway = OwlSonicSharedGateway(
        OwlSonic2Api(cloud.client),
        onRouteNotFound: () => told++,
      );
      resolver = SharedSourceResolver(gateway: gateway, now: () => clock)
        ..setOwner('acc-a');
      cloud.backend.on(assetRoute, (_) => FakeReply.error(404, 'NOT_FOUND'));
      expect(await resolver.choose(ref), isA<UseProvider>());
      expect(await resolver.choose(ref), isA<UseProvider>());
      expect(told, 1);
      expect(cloud.backend.to(assetRoute), hasLength(1));
    },
  );

  test(
    'business NOT_FOUND / TEMPORARILY_UNAVAILABLE (HTTP 200) are not errors',
    () async {
      cloud.backend.on(
        assetRoute,
        (_) => FakeReply(200, _fx('playback_asset_resolve_no_asset')),
      );
      expect(await resolver.choose(ref), isA<UseProvider>());
      expect(cloud.session.status, AuthStatus.signedIn);
    },
  );

  test('the error fixtures are the documented codes', () {
    expect(
      (_fx('error_playback_unauthorized')['error'] as Map)['code'],
      'UNAUTHORIZED',
    );
    expect(
      (_fx('error_playback_invalid_asset_id')['error'] as Map)['code'],
      'INVALID_REQUEST',
    );
    expect(
      (_fx('error_playback_rate_limited')['error'] as Map)['code'],
      'RATE_LIMITED',
    );
  });
}
