import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/cloud/playback_progress_reporter.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';

import 'support/fake_owlsonic_backend.dart';

const _e1 = '018f2c3a-0000-7000-8000-0000000000e1';

void main() {
  late FakeCloud cloud;
  late AccountScope scope;
  late PlaybackProgressReporter reporter;
  var clock = DateTime.utc(2026, 10, 23, 12);
  var enabled = true;

  setUp(() async {
    clock = DateTime.utc(2026, 10, 23, 12);
    enabled = true;
    cloud = FakeCloud(initialTokens: tokens());
    await cloud.session.restore();
    scope = AccountScope()..change('acc-a');
    reporter = PlaybackProgressReporter(
      api: OwlSonic2Api(cloud.client),
      scope: scope,
      isEnabled: () => enabled,
      now: () => clock,
    );
    cloud.backend.on(
      'PUT /v1/me/progress',
      (r) => FakeReply(200, {
        'applied': true,
        'progress': {
          'ref': r.json['ref'],
          'position_ms': r.json['position_ms'],
          'duration_ms': r.json['duration_ms'],
          'client_updated_at': r.json['client_updated_at'],
          'updated_at': r.json['client_updated_at'],
        },
      }),
    );
  });

  List<RecordedRequest> puts() => cloud.backend.to('PUT /v1/me/progress');
  const ref = ExternalLibraryRef(_e1);

  test('ticks are throttled; a pause is sent at once', () async {
    await reporter.onPosition(ref, position: const Duration(seconds: 5));
    clock = clock.add(const Duration(seconds: 5));
    await reporter.onPosition(ref, position: const Duration(seconds: 10));
    expect(puts(), hasLength(1));

    clock = clock.add(const Duration(seconds: 16));
    await reporter.onPosition(ref, position: const Duration(seconds: 26));
    expect(puts(), hasLength(2));

    await reporter.onPause(ref, position: const Duration(seconds: 27));
    expect(puts(), hasLength(3));
    expect(puts().last.json['position_ms'], 27000);
    expect(puts().last.json['ref'], {'kind': 'external', 'id': _e1});
  });

  test('each item is throttled on its own', () async {
    await reporter.onPosition(ref, position: const Duration(seconds: 1));
    await reporter.onPosition(
      const TrackItemRef('018f2c3a-0000-7000-8000-0000000000a1'),
      position: const Duration(seconds: 1),
    );
    expect(puts(), hasLength(2));
  });

  test('feature off or signed out: nothing is sent', () async {
    enabled = false;
    await reporter.onPause(ref, position: const Duration(seconds: 1));
    enabled = true;
    scope.change(null);
    await reporter.onPause(ref, position: const Duration(seconds: 1));
    expect(puts(), isEmpty);
  });

  test('a failed write is swallowed', () async {
    cloud.backend.offline = true;
    await reporter.onPause(ref, position: const Duration(seconds: 1));
    cloud.backend.offline = false;
    await reporter.onPause(ref, position: const Duration(seconds: 2));
    expect(puts(), hasLength(1));
  });

  test('duration is sent only when it is known', () async {
    await reporter.onPause(ref, position: const Duration(seconds: 1));
    expect(puts().single.json.containsKey('duration_ms'), isFalse);
    await reporter.onPause(
      ref,
      position: const Duration(seconds: 2),
      duration: const Duration(seconds: 200),
    );
    expect(puts().last.json['duration_ms'], 200000);
  });
}
