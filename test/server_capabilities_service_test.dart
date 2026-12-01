import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/cloud/server_capabilities_service.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';

ServerCapabilities caps({bool home = true, bool playback = false}) =>
    ServerCapabilities(
      sharedPlayback: playback,
      sharedIngestion: false,
      unifiedLibrary: false,
      home: home,
      waveCandidates: false,
      syncCapabilities: const {'sync-ext.v1'},
      limits: null,
      consentVersionRequired: 1,
      serverTime: DateTime.utc(2026),
    );

void main() {
  late AccountScope scope;
  late int calls;
  late Future<ServerCapabilities> Function() fetch;
  var clock = DateTime.utc(2026, 10, 23, 12);

  ServerCapabilitiesService build({
    Duration gap = const Duration(seconds: 30),
  }) => ServerCapabilitiesService(
    fetch: () {
      calls++;
      return fetch();
    },
    scope: scope,
    now: () => clock,
    minRefreshGap: gap,
  );

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 5));

  setUp(() {
    clock = DateTime.utc(2026, 10, 23, 12);
    scope = AccountScope();
    calls = 0;
    fetch = () async => caps();
  });

  test('signed out: nothing known, every feature off, no request', () {
    final service = build();
    expect(service.state.value.known, isFalse);
    for (final f in ServerFeature.values) {
      expect(service.isEnabled(f), isFalse);
    }
    expect(calls, 0);
  });

  test('sign-in loads capabilities for that account', () async {
    final service = build();
    scope.change('a');
    await settle();
    expect(service.state.value.known, isTrue);
    expect(service.isEnabled(ServerFeature.home), isTrue);
    expect(service.isEnabled(ServerFeature.sharedPlayback), isFalse);
  });

  test('a 404 (all off) is an answer, not an error', () async {
    fetch = () async => const ServerCapabilities.off();
    final service = build();
    scope.change('a');
    await settle();
    expect(service.state.value.known, isTrue);
    expect(service.state.value.capabilities.anyEnabled, isFalse);
  });

  test(
    'account switch drops the old account\'s capabilities at once',
    () async {
      final service = build();
      scope.change('a');
      await settle();
      final gate = Completer<ServerCapabilities>();
      fetch = () => gate.future;
      scope.change('b');
      expect(service.state.value.known, isFalse, reason: 'A\'s answer is gone');
      expect(service.isEnabled(ServerFeature.home), isFalse);
      gate.complete(caps(home: false, playback: true));
      await settle();
      expect(service.isEnabled(ServerFeature.sharedPlayback), isTrue);
      expect(service.isEnabled(ServerFeature.home), isFalse);
    },
  );

  test('a late answer for the previous account is discarded', () async {
    final gate = Completer<ServerCapabilities>();
    fetch = () => gate.future;
    final service = build();
    scope.change('a');
    fetch = () async => caps(home: false);
    scope.change('b');
    gate.complete(caps(home: true, playback: true));
    await settle();
    expect(service.isEnabled(ServerFeature.sharedPlayback), isFalse);
    expect(service.state.value.known, isTrue, reason: 'B asked for itself');
    expect(service.isEnabled(ServerFeature.home), isFalse);
    expect(calls, 2);
  });

  test('sign-out clears everything', () async {
    final service = build();
    scope.change('a');
    await settle();
    scope.change(null);
    expect(service.state.value.known, isFalse);
    expect(service.isEnabled(ServerFeature.home), isFalse);
  });

  test('a failed fetch leaves all features off and does not throw', () async {
    fetch = () async => throw StateError('offline');
    final service = build();
    scope.change('a');
    await settle();
    expect(service.state.value.known, isFalse);
    expect(service.isEnabled(ServerFeature.home), isFalse);
  });

  test('a failure keeps the last good answer of the same account', () async {
    final service = build();
    scope.change('a');
    await settle();
    fetch = () async => throw StateError('offline');
    await service.refresh();
    expect(service.isEnabled(ServerFeature.home), isTrue);
  });

  test('a 404 from a gated route re-reads, but not in a loop', () async {
    final service = build();
    scope.change('a');
    await settle();
    expect(calls, 1);

    await service.onGatedRouteNotFound();
    expect(calls, 1, reason: 'too soon after the last attempt');

    clock = clock.add(const Duration(seconds: 31));
    fetch = () async => caps(home: false);
    await service.onGatedRouteNotFound();
    expect(calls, 2);
    expect(service.isEnabled(ServerFeature.home), isFalse);
  });

  test('concurrent refreshes share one request', () async {
    final gate = Completer<ServerCapabilities>();
    fetch = () => gate.future;
    final service = build();
    scope.change('a');
    final first = service.refresh();
    final second = service.refresh();
    gate.complete(caps());
    await Future.wait([first, second]);
    expect(calls, 1);
  });

  test('the same account signing in again keeps the cache', () async {
    final service = build();
    scope.change('a');
    await settle();
    scope.change('a');
    expect(service.state.value.known, isTrue);
    expect(calls, 1);
  });
}
