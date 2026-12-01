import 'dart:async';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/config/owlsonic_api_config.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_client.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/core/services/cloud/cloud_sync_coordinator.dart';
import 'package:owlsonic/core/services/cloud/sync_engine.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/repositories/cloud_local_store.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic_cloud_repositories.dart';

import 'support/fake_owlsonic_backend.dart';

class _MemOwner implements CloudAccountOwnerStore {
  String? value;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String? accountId) async => value = accountId;
}

class _MemCursor implements SyncCursorStore {
  String? value;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String cursor) async => value = cursor;
  @override
  Future<void> clear() async => value = null;
}

void main() {
  group('OwlSonicApiClient transient retries', () {
    late FakeCloud cloud;
    late OwlSonicApiClient resilientClient;
    late List<Duration> sleeps;

    setUp(() async {
      sleeps = <Duration>[];
      cloud = FakeCloud(initialTokens: tokens());
      await cloud.session.restore();
      final dio = Dio(BaseOptions(baseUrl: 'https://api.example.test'))
        ..httpClientAdapter = cloud.backend;
      resilientClient = OwlSonicApiClient(
        config: OwlSonicApiConfig(
          environment: OwlSonicEnvironment.production,
          baseUrl: 'https://api.owlsonic.stream',
          maxTransientRetries: 2,
        ),
        session: cloud.session,
        dio: dio,
        sleep: (d) async => sleeps.add(d),
      );
    });

    test(
      'GET survives transient offline + 503 blips and succeeds on retry',
      () async {
        var calls = 0;
        cloud.backend.on('GET /v1/me', (_) {
          calls++;
          if (calls == 1) {
            return FakeReply.error(503, 'SERVICE_UNAVAILABLE', retryable: true);
          }
          return const FakeReply(200, {
            'id': 'u1',
            'email': 'u@owlsonic.stream',
          });
        });
        cloud.backend.offline = true;
        resilientClient = OwlSonicApiClient(
          config: OwlSonicApiConfig(
            environment: OwlSonicEnvironment.production,
            baseUrl: 'https://api.owlsonic.stream',
            maxTransientRetries: 2,
          ),
          session: cloud.session,
          dio: Dio(BaseOptions(baseUrl: 'https://api.example.test'))
            ..httpClientAdapter = cloud.backend,
          sleep: (d) async {
            sleeps.add(d);
            cloud.backend.offline = false;
          },
        );

        final res = await resilientClient.getJson('/v1/me');
        expect(res['id'], 'u1');
        expect(sleeps, hasLength(2));
      },
    );

    test(
      'POST retries only when Idempotency-Key is present, never otherwise',
      () async {
        var idempotentCalls = 0;
        cloud.backend.on('POST /v1/tracks/preflight', (_) {
          idempotentCalls++;
          if (idempotentCalls == 1) {
            return FakeReply.error(502, 'BAD_GATEWAY', retryable: true);
          }
          return const FakeReply(200, {
            'status': 'upload_required',
            'deduplicated': false,
          });
        });

        final ok = await resilientClient.postJson(
          '/v1/tracks/preflight',
          headers: const {'Idempotency-Key': 'idem-1'},
          body: const {},
        );
        expect(ok['status'], 'upload_required');
        expect(idempotentCalls, 2);

        var unsafeCalls = 0;
        cloud.backend.on('POST /v1/playlists', (_) {
          unsafeCalls++;
          return FakeReply.error(503, 'SERVICE_UNAVAILABLE', retryable: true);
        });
        await expectLater(
          resilientClient.postJson('/v1/playlists', body: const {'name': 'X'}),
          throwsA(isA<OwlSonicApiException>()),
        );
        expect(
          unsafeCalls,
          1,
          reason: 'non-idempotent POST must never duplicate',
        );
      },
    );

    test(
      '/v1/playback/ routes never wait on retries so provider fallback is instant',
      () async {
        var playbackCalls = 0;
        cloud.backend.on('POST /v1/playback/resolve', (_) {
          playbackCalls++;
          return FakeReply.error(503, 'SERVICE_UNAVAILABLE', retryable: true);
        });

        await expectLater(
          resilientClient.postJson(
            '/v1/playback/resolve',
            headers: const {'Idempotency-Key': 'idem-play'},
            body: const {},
          ),
          throwsA(isA<OwlSonicApiException>()),
        );
        expect(playbackCalls, 1);
      },
    );
  });

  group('CloudSyncCoordinator self-healing', () {
    test(
      'recovers automatically via backoff timer and networkChanges when VPN heals',
      () async {
        final db = AppDatabase(NativeDatabase.memory());
        final cloud = FakeCloud(initialTokens: tokens());
        cloud.backend.on(
          'GET /v1/me',
          (_) => const FakeReply(200, {
            'id': '018f2c3a-0000-7000-8000-000000000001',
            'email': 'u@owlsonic.stream',
            'created_at': '2026-01-01T00:00:00Z',
          }),
        );
        cloud.backend.on(
          'GET /v1/sync',
          (_) => const FakeReply(200, {
            'mode': 'snapshot',
            'events': <Object>[],
            'next_cursor': '1',
            'has_more': false,
          }),
        );

        final netController = StreamController<void>.broadcast();
        final cursors = <String, _MemCursor>{};
        final coordinator = CloudSyncCoordinator(
          session: cloud.session,
          configured: true,
          account: OwlSonicAccountRepository(cloud.client),
          remote: OwlSonicSyncRepository(cloud.client),
          local: CloudLocalStore(db),
          owner: _MemOwner(),
          cursorsFor: (id) => cursors.putIfAbsent(id, _MemCursor.new),
          autoRetryBaseDelay: const Duration(milliseconds: 40),
          networkChanges: netController.stream,
        );
        addTearDown(() async {
          await coordinator.dispose();
          await netController.close();
          await db.close();
        });

        // Start while VPN/network is stalled:
        cloud.backend.offline = true;
        await coordinator.start();
        await pumpEventQueue();
        expect(coordinator.status.phase, CloudSyncPhase.failed);
        expect(coordinator.status.lastErrorCode, 'network_unavailable');

        // Silent VPN upstream recovery (no OS interface event): backoff timer heals!
        cloud.backend.offline = false;
        await Future<void>.delayed(const Duration(milliseconds: 180));
        await pumpEventQueue();
        expect(coordinator.status.phase, CloudSyncPhase.idle);
        expect(coordinator.status.lastSyncedAt, isNotNull);

        // Fail once more, then emit OS networkChanges -> immediate recovery:
        cloud.backend.offline = true;
        await coordinator.requestSync();
        expect(coordinator.status.phase, CloudSyncPhase.failed);

        cloud.backend.offline = false;
        netController.add(null);
        await Future<void>.delayed(const Duration(milliseconds: 80));
        await pumpEventQueue();
        expect(coordinator.status.phase, CloudSyncPhase.idle);
      },
    );
  });
}
