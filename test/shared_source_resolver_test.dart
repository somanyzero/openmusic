import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/playback/shared_source_resolver.dart';

class _Gateway implements SharedAvailabilityGateway {
  _Gateway(this.handler);
  Future<SharedStream?> Function(ProviderRef ref) handler;
  final calls = <ProviderRef>[];

  @override
  Future<SharedStream?> resolve(ProviderRef ref) {
    calls.add(ref);
    return handler(ref);
  }
}

void main() {
  const yt = ProviderRef('youtube', 'abc');
  var clock = DateTime.utc(2026, 10, 23, 12);
  late _Gateway gateway;
  late SharedSourceResolver resolver;

  SharedStream stream({Duration ttl = const Duration(minutes: 15)}) =>
      SharedStream(
        uri: Uri.parse('https://s3.test/x?sig=1'),
        expiresAt: clock.add(ttl),
      );

  SharedSourceResolver build({
    Duration budget = const Duration(milliseconds: 80),
  }) =>
      SharedSourceResolver(gateway: gateway, now: () => clock, budget: budget)
        ..setOwner('acc-a');

  setUp(() {
    clock = DateTime.utc(2026, 10, 23, 12);
    gateway = _Gateway((_) async => stream());
    resolver = build();
  });

  test('an available asset is used, then served from memory', () async {
    expect(await resolver.choose(yt), isA<UseShared>());
    expect(await resolver.choose(yt), isA<UseShared>());
    expect(gateway.calls, hasLength(1));
  });

  test(
    'NOT_FOUND falls back and is cached only for the negative TTL',
    () async {
      gateway.handler = (_) async => null;
      final first = await resolver.choose(yt) as UseProvider;
      expect(first.reason, FallbackReason.notFound);
      await resolver.choose(yt);
      expect(gateway.calls, hasLength(1));

      clock = clock.add(const Duration(minutes: 3));
      await resolver.choose(yt);
      expect(gateway.calls, hasLength(2), reason: 'negative answer expired');
    },
  );

  test('invalidate shows a newly ready own contribution at once', () async {
    gateway.handler = (_) async => null;
    await resolver.choose(yt);
    gateway.handler = (_) async => stream();
    resolver.invalidate(yt);
    expect(await resolver.choose(yt), isA<UseShared>());
  });

  test('a stream near expiry is asked for again', () async {
    await resolver.choose(yt);
    clock = clock.add(const Duration(minutes: 14, seconds: 30));
    await resolver.choose(yt);
    expect(gateway.calls, hasLength(2));
  });

  test(
    'a slow backend costs at most the budget, and warms the cache',
    () async {
      final slow = Completer<SharedStream?>();
      gateway.handler = (_) => slow.future;
      final watch = Stopwatch()..start();
      final choice = await resolver.choose(yt);
      expect((choice as UseProvider).reason, FallbackReason.timeout);
      expect(watch.elapsedMilliseconds, lessThan(400));

      slow.complete(stream());
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(
        await resolver.choose(yt),
        isA<UseShared>(),
        reason: 'the late answer serves the next request',
      );
      expect(gateway.calls, hasLength(1));
    },
  );

  test('concurrent choices and prefetch share one request', () async {
    final slow = Completer<SharedStream?>();
    gateway.handler = (_) => slow.future;
    resolver.prefetch([yt, yt]);
    final a = resolver.choose(yt, within: const Duration(seconds: 1));
    final b = resolver.choose(yt, within: const Duration(seconds: 1));
    slow.complete(stream());
    expect(await a, isA<UseShared>());
    expect(await b, isA<UseShared>());
    expect(gateway.calls, hasLength(1));
  });

  test(
    '429 pauses all lookups until Retry-After and plays the provider',
    () async {
      gateway.handler = (_) async => throw const SharedResolveException(
        SharedResolveFailureKind.rateLimited,
        retryAfter: Duration(seconds: 30),
      );
      expect(
        ((await resolver.choose(yt)) as UseProvider).reason,
        FallbackReason.rateLimited,
      );
      const other = ProviderRef('youtube', 'zzz');
      expect(
        ((await resolver.choose(other)) as UseProvider).reason,
        FallbackReason.rateLimited,
      );
      expect(
        gateway.calls,
        hasLength(1),
        reason: 'no request while cooling down',
      );

      clock = clock.add(const Duration(seconds: 31));
      gateway.handler = (_) async => stream();
      expect(await resolver.choose(other), isA<UseShared>());
    },
  );

  test(
    'feature off (404 on a gated route) is remembered, not hammered',
    () async {
      gateway.handler = (_) async => throw const SharedResolveException(
        SharedResolveFailureKind.featureOff,
      );
      expect(
        ((await resolver.choose(yt)) as UseProvider).reason,
        FallbackReason.featureOff,
      );
      await resolver.choose(const ProviderRef('youtube', 'other'));
      expect(gateway.calls, hasLength(1));
    },
  );

  test('network, 5xx and unknown errors fall back and retry soon', () async {
    for (final kind in [
      SharedResolveFailureKind.network,
      SharedResolveFailureKind.server,
      SharedResolveFailureKind.unauthorized,
    ]) {
      resolver = build();
      gateway.handler = (_) async => throw SharedResolveException(kind);
      expect(await resolver.choose(yt), isA<UseProvider>(), reason: '$kind');
    }
    resolver = build();
    gateway.handler = (_) async => throw StateError('boom');
    expect(
      ((await resolver.choose(yt)) as UseProvider).reason,
      FallbackReason.failure,
    );
    clock = clock.add(const Duration(seconds: 21));
    gateway.handler = (_) async => stream();
    expect(await resolver.choose(yt), isA<UseShared>());
  });

  group('account isolation', () {
    test('signed out: never asks the backend', () async {
      resolver.setOwner(null);
      expect(
        ((await resolver.choose(yt)) as UseProvider).reason,
        FallbackReason.disabled,
      );
      expect(gateway.calls, isEmpty);
    });

    test('switching accounts drops cached streams and cooldowns', () async {
      await resolver.choose(yt);
      resolver.setOwner('acc-b');
      await resolver.choose(yt);
      expect(gateway.calls, hasLength(2));
    });

    test('an answer in flight for account A is not cached for B', () async {
      final slow = Completer<SharedStream?>();
      gateway.handler = (_) => slow.future;
      unawaited(resolver.choose(yt));
      resolver.setOwner('acc-b');
      slow.complete(stream());
      await Future<void>.delayed(const Duration(milliseconds: 10));
      gateway.handler = (_) async => null;
      final choice = await resolver.choose(yt) as UseProvider;
      expect(choice.reason, FallbackReason.notFound);
      expect(gateway.calls, hasLength(2));
    });
  });

  test('a rejected stream URL is not reused', () async {
    await resolver.choose(yt);
    resolver.reportStreamRejected(yt);
    await resolver.choose(yt);
    expect(gateway.calls, hasLength(2));
  });

  test('a stream is never printed with its URL', () {
    expect(stream().toString(), isNot(contains('sig=')));
  });

  group('followAccount', () {
    test('a resolver built while signed out works after the sign-in', () async {
      final scope = AccountScope();
      final late = SharedSourceResolver(gateway: gateway, now: () => clock)
        ..followAccount(scope);
      expect(
        await late.choose(yt),
        isA<UseProvider>(),
        reason: 'signed out: nothing is asked of the server',
      );
      expect(gateway.calls, isEmpty);

      scope.change('acc-a');
      expect(await late.choose(yt), isA<UseShared>());
      expect(gateway.calls, hasLength(1));
    });

    test('an account switch drops the previous account\'s answers', () async {
      final scope = AccountScope()..change('acc-a');
      final r = SharedSourceResolver(gateway: gateway, now: () => clock)
        ..followAccount(scope);
      expect(await r.choose(yt), isA<UseShared>());

      scope.change('acc-b');
      expect(await r.choose(yt), isA<UseShared>());
      expect(
        gateway.calls,
        hasLength(2),
        reason: 'B asks again; A\'s cached URL is never reused',
      );

      scope.change(null);
      expect(await r.choose(yt), isA<UseProvider>());
    });
  });

  test(
    'a very short signed-URL lifetime (dev server) is still usable, then renewed',
    () async {
      gateway = _Gateway((_) async => stream(ttl: const Duration(seconds: 15)));
      resolver = build();
      expect(await resolver.choose(yt), isA<UseShared>());
      expect(
        await resolver.choose(yt),
        isA<UseShared>(),
        reason: 'cached inside the lifetime',
      );
      expect(gateway.calls, hasLength(1));
      clock = clock.add(const Duration(seconds: 12));
      expect(await resolver.choose(yt), isA<UseShared>());
      expect(gateway.calls, hasLength(2), reason: 'renewed before it expires');
    },
  );
}
