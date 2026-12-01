import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/ingestion/publication_status_service.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';

import 'support/fake_owlsonic_backend.dart';

const _s1 = '018f2c3a-0000-7000-8000-000000000001';
const _s2 = '018f2c3a-0000-7000-8000-000000000002';

Map<String, Object?> _view(
  String id,
  String status, {
  String state = 'finalized',
}) {
  final base = Map<String, Object?>.from(
    jsonDecode(
          File(
                'test/contract/fixtures/ingestion_publication_awaiting_verification.json',
              )
              .readAsStringSync()
              .replaceAll('<uuid-1>', id)
              .replaceAllMapped(
                RegExp(r'<uuid-(\d+)>'),
                (m) => '018f2c3a-0000-7000-8000-${m[1]!.padLeft(12, '0')}',
              )
              .replaceAll('<timestamp>', '2026-10-23T10:00:00Z'),
        )
        as Map,
  );
  return base
    ..['id'] = id
    ..['publication_status'] = status
    ..['state'] = state;
}

void main() {
  late FakeCloud cloud;
  late AccountScope scope;
  late PublicationStatusService service;
  var now = DateTime.utc(2026, 10, 24, 12);
  const route = 'GET /v1/audio-ingestions';

  setUp(() async {
    GoogleFonts.config.allowRuntimeFetching = false;
    now = DateTime.utc(2026, 10, 24, 12);
    cloud = FakeCloud(initialTokens: tokens());
    await cloud.session.restore();
    scope = AccountScope()..change('acc-a');
    service = PublicationStatusService(
      api: OwlSonic2Api(cloud.client),
      scope: scope,
      now: () => now,
    );
  });

  test(
    'maps every contribution to its publication status, apart from the upload state',
    () async {
      cloud.backend.on(
        route,
        (_) => FakeReply(200, {
          'items': [
            _view(_s1, 'awaiting_verification'),
            _view(_s2, 'verified_shared_ready'),
          ],
          'next_cursor': null,
        }),
      );
      await service.refresh();
      expect(service.statuses.value, {
        _s1: PublicationStatus.awaitingVerification,
        _s2: PublicationStatus.verifiedSharedReady,
      });
    },
  );

  test(
    'reads are throttled (no polling) unless the user asks; concurrent calls share one request',
    () async {
      cloud.backend.on(
        route,
        (_) => FakeReply(200, {
          'items': [_view(_s1, 'awaiting_verification')],
          'next_cursor': null,
        }),
      );
      await Future.wait([service.refresh(), service.refresh()]);
      expect(cloud.backend.to(route), hasLength(1));
      await service.refresh();
      expect(
        cloud.backend.to(route),
        hasLength(1),
        reason: 'inside the minimum interval',
      );
      await service.refresh(force: true);
      expect(cloud.backend.to(route), hasLength(2));
      now = now.add(const Duration(seconds: 16));
      await service.refresh();
      expect(cloud.backend.to(route), hasLength(3));
    },
  );

  test(
    'a status moves from awaiting to verified to revoked on later reads',
    () async {
      var status = 'awaiting_verification';
      cloud.backend.on(
        route,
        (_) => FakeReply(200, {
          'items': [_view(_s1, status)],
          'next_cursor': null,
        }),
      );
      await service.refresh();
      expect(
        service.statuses.value[_s1],
        PublicationStatus.awaitingVerification,
      );
      status = 'verified_shared_ready';
      await service.refresh(force: true);
      expect(
        service.statuses.value[_s1],
        PublicationStatus.verifiedSharedReady,
      );
      status = 'revoked';
      await service.refresh(force: true);
      expect(service.statuses.value[_s1], PublicationStatus.revoked);
    },
  );

  test(
    'offline keeps the last known statuses, flags the failure, and recovers',
    () async {
      cloud.backend.on(
        route,
        (_) => FakeReply(200, {
          'items': [_view(_s1, 'verified_shared_ready')],
          'next_cursor': null,
        }),
      );
      await service.refresh();
      cloud.backend.on(
        route,
        (_) => FakeReply.error(503, 'SERVICE_UNAVAILABLE', retryable: true),
      );
      await service.refresh(force: true);
      expect(service.failed.value, isTrue);
      expect(
        service.statuses.value[_s1],
        PublicationStatus.verifiedSharedReady,
      );
      cloud.backend.on(
        route,
        (_) => FakeReply(200, {
          'items': [_view(_s1, 'verified_shared_ready')],
          'next_cursor': null,
        }),
      );
      await service.refresh(force: true);
      expect(service.failed.value, isFalse);
    },
  );

  test(
    'the next page is read, bounded; another account sees nothing of the first',
    () async {
      var call = 0;
      cloud.backend.on(route, (_) {
        call++;
        return FakeReply(200, {
          'items': [_view(call == 1 ? _s1 : _s2, 'awaiting_verification')],
          'next_cursor': call == 1 ? 'c1' : null,
        });
      });
      await service.refresh();
      expect(service.statuses.value.keys, {_s1, _s2});
      expect(cloud.backend.to(route).last.query['cursor'], 'c1');

      scope.change('acc-b');
      expect(service.statuses.value, isEmpty);
    },
  );

  test('an answer that arrives after an account switch is dropped', () async {
    cloud.backend.on(route, (_) {
      scope.change('acc-b');
      return FakeReply(200, {
        'items': [_view(_s1, 'verified_shared_ready')],
        'next_cursor': null,
      });
    });
    await service.refresh();
    expect(service.statuses.value, isEmpty);
  });
}
