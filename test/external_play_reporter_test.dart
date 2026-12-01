import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/cloud/external_play_reporter.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';

import 'support/fake_owlsonic_backend.dart';

const _e1 = '018f2c3a-0000-7000-8000-0000000000e1';
const _e2 = '018f2c3a-0000-7000-8000-0000000000e2';

void main() {
  late FakeCloud cloud;
  late AppDatabase db;
  late AccountScope scope;
  late ExternalPlayReporter reporter;
  var enabled = true;
  var ids = 0;

  setUp(() async {
    enabled = true;
    ids = 0;
    cloud = FakeCloud(initialTokens: tokens());
    await cloud.session.restore();
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    scope = AccountScope()..change('acc-a');
    reporter = ExternalPlayReporter(
      db: db,
      api: OwlSonic2Api(cloud.client),
      scope: scope,
      isEnabled: () => enabled,
      newId: () =>
          '018f2c3a-0000-7000-8000-${(++ids).toString().padLeft(12, '0')}',
      now: () => DateTime.utc(2026, 10, 23, 12),
    );
  });

  Future<List<ExternalPlayEventTableData>> rows() =>
      db.select(db.externalPlayEventTable).get();

  FakeReply ok(int n) => FakeReply(200, {'accepted': n, 'duplicates': 0});

  test(
    'a play is stored first, sent with its event id, then confirmed',
    () async {
      cloud.backend.on('POST /v1/history/external-events', (_) => ok(1));
      await reporter.record(_e1, listenedMs: 4000);
      await reporter.flush();
      final sent = cloud.backend
          .to('POST /v1/history/external-events')
          .single
          .json;
      final event = (sent['events'] as List).single as Map;
      expect(event['external_item_id'], _e1);
      expect(event['listened_ms'], 4000);
      expect(event['id'], '018f2c3a-0000-7000-8000-000000000001');
      expect((await rows()).single.pending, isFalse);
    },
  );

  test(
    'offline: the play stays pending and is sent later with the SAME id',
    () async {
      cloud.backend.offline = true;
      await reporter.record(_e1, listenedMs: 4000);
      await reporter.flush();
      expect((await rows()).single.pending, isTrue);

      cloud.backend.offline = false;
      cloud.backend.on('POST /v1/history/external-events', (_) => ok(1));
      expect(await reporter.flush(), 1);
      final id =
          ((cloud.backend
                          .to('POST /v1/history/external-events')
                          .single
                          .json['events']
                      as List)
                  .single
              as Map)['id'];
      expect(id, (await rows()).single.eventId);
    },
  );

  test('a server failure keeps the plays; they are not dropped', () async {
    cloud.backend.on(
      'POST /v1/history/external-events',
      (_) => FakeReply.error(503, 'SERVICE_UNAVAILABLE', retryable: true),
    );
    await reporter.record(_e1, listenedMs: 1000);
    expect(await reporter.flush(), 0);
    expect((await rows()).single.pending, isTrue);
  });

  test(
    'a refused batch is retried one by one; only the refused play is dropped',
    () async {
      cloud.backend.on('POST /v1/history/external-events', (r) {
        final events = r.json['events'] as List;
        if (events.any((e) => (e as Map)['external_item_id'] == _e2)) {
          return FakeReply.error(404, 'LIBRARY_ITEM_NOT_FOUND');
        }
        return ok(events.length);
      });
      cloud.backend.offline = true;
      await reporter.record(_e1, listenedMs: 1000);
      await reporter.record(_e2, listenedMs: 1000);
      // Let the sends started by record() fail while still offline.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      cloud.backend.offline = false;

      expect(await reporter.flush(), 1);

      final all = await rows();
      expect(
        all.where((r) => r.pending),
        isEmpty,
        reason: 'nothing is retried forever',
      );
      expect(
        cloud.backend.to('POST /v1/history/external-events'),
        hasLength(3),
      );
    },
  );

  test('plays are sent in batches', () async {
    reporter = ExternalPlayReporter(
      db: db,
      api: OwlSonic2Api(cloud.client),
      scope: scope,
      isEnabled: () => enabled,
      batchSize: 2,
    );
    cloud.backend.offline = true;
    for (var i = 0; i < 5; i++) {
      await reporter.record(_e1, listenedMs: 1000 + i);
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
    cloud.backend.offline = false;
    cloud.backend.on(
      'POST /v1/history/external-events',
      (r) => ok((r.json['events'] as List).length),
    );
    expect(await reporter.flush(), 5);
    expect(cloud.backend.to('POST /v1/history/external-events'), hasLength(3));
  });

  test(
    'nothing is recorded when signed out, and nothing sent when the feature is off',
    () async {
      scope.change(null);
      await reporter.record(_e1, listenedMs: 1000);
      expect(await rows(), isEmpty);

      scope.change('acc-a');
      enabled = false;
      await reporter.record(_e1, listenedMs: 1000);
      expect(await reporter.flush(), 0);
      expect(cloud.backend.requests, isEmpty);
      expect((await rows()).single.pending, isTrue);
    },
  );

  test('a zero-length play is not a play', () async {
    await reporter.record(_e1, listenedMs: 0);
    expect(await rows(), isEmpty);
  });
}
