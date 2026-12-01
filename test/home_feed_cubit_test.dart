import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/layers/presentation/features/home/bloc/home_feed_cubit.dart';

import 'support/fake_owlsonic_backend.dart';

Map<String, dynamic> homeFixture() =>
    jsonDecode(
          File('test/contract/fixtures/home.json')
              .readAsStringSync()
              .replaceAllMapped(
                RegExp(r'<uuid-(\d+)>'),
                (m) => '018f2c3a-0000-7000-8000-${m[1]!.padLeft(12, '0')}',
              )
              .replaceAll('<timestamp>', '2026-10-23T10:00:00Z')
              .replaceAll('<cursor>', 'cur'),
        )
        as Map<String, dynamic>;

Map<String, Object?> item(
  String id, {
  String kind = 'track',
  String availability = 'cloud_member',
}) => {
  'item_ref': {
    'kind': kind,
    'id': '018f2c3a-0000-7000-8000-${id.padLeft(12, '0')}',
  },
  'title': 'T$id',
  'artists': ['A'],
  'duration_ms': 1000,
  'has_artwork': false,
  'availability': availability,
  'reason': null,
};

void main() {
  late FakeCloud cloud;
  late AccountScope scope;
  late HomeFeedCubit cubit;
  var enabled = true;

  setUp(() async {
    enabled = true;
    cloud = FakeCloud(initialTokens: tokens());
    await cloud.session.restore();
    scope = AccountScope()..change('acc-a');
    cubit = HomeFeedCubit(
      api: OwlSonic2Api(cloud.client),
      scope: scope,
      isEnabled: () => enabled,
    );
    addTearDown(cubit.close);
  });

  test('loads the real sections; empty ones stay empty', () async {
    cloud.backend.on('GET /v1/home', (_) => FakeReply(200, homeFixture()));
    await cubit.load();
    final state = cubit.state as HomeFeedLoaded;
    expect(state.section(HomeSectionId.popular)!.items, isEmpty);
    expect(state.section(HomeSectionId.recommended)!.items, isEmpty);
    expect(state.feed.waveModes.balanced, isTrue);
  });

  test('server Home off: unavailable, and nothing is requested', () async {
    enabled = false;
    await cubit.load();
    expect(cubit.state, isA<HomeFeedUnavailable>());
    expect(cloud.backend.requests, isEmpty);
  });

  test('signed out: idle', () async {
    scope.change(null);
    await cubit.load();
    expect(cubit.state, isA<HomeFeedIdle>());
  });

  test('a failure is reported with whether to retry', () async {
    cloud.backend.on(
      'GET /v1/home',
      (_) => FakeReply.error(503, 'SERVICE_UNAVAILABLE', retryable: true),
    );
    await cubit.load();
    expect((cubit.state as HomeFeedFailed).retryable, isTrue);
    cloud.backend.on(
      'GET /v1/home',
      (_) => FakeReply.error(401, 'UNAUTHORIZED'),
    );
    await cubit.load();
    expect(cubit.state, isA<HomeFeedFailed>());
  });

  test('an answer that arrives after an account switch is discarded', () async {
    final gate = Completer<FakeReply>();
    cloud.backend.on('GET /v1/home', (_) => gate.future);
    final loading = cubit.load();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    scope.change('acc-b');
    gate.complete(FakeReply(200, homeFixture()));
    await loading;
    expect(cubit.state, isA<HomeFeedIdle>());
  });

  test('switching account clears the feed', () async {
    cloud.backend.on('GET /v1/home', (_) => FakeReply(200, homeFixture()));
    await cubit.load();
    scope.change('acc-b');
    expect(cubit.state, isA<HomeFeedIdle>());
  });

  test('more recent_library items are appended without repeats', () async {
    final feed = homeFixture();
    final sections = feed['sections'] as List;
    final recent =
        sections.firstWhere((s) => s['id'] == 'recent_library')
            as Map<String, dynamic>;
    recent
      ..['status'] = 'ok'
      ..['items'] = [item('1'), item('2')]
      ..['next_cursor'] = 'c1';
    cloud.backend
      ..on('GET /v1/home', (_) => FakeReply(200, feed))
      ..on('GET /v1/home/sections/recent_library', (r) {
        expect(r.query['cursor'], 'c1');
        return FakeReply(200, {
          'id': 'recent_library',
          'items': [item('2'), item('3')],
          'next_cursor': null,
        });
      });
    await cubit.load();
    await cubit.loadMore(HomeSectionId.recentLibrary);

    final loaded = cubit.state as HomeFeedLoaded;
    final merged = loaded.section(HomeSectionId.recentLibrary)!;
    expect(merged.items.map((i) => i.title), ['T1', 'T2', 'T3']);
    expect(merged.nextCursor, isNull);
    expect(loaded.loadingMore, isEmpty);

    await cubit.loadMore(HomeSectionId.recentLibrary);
    expect(
      cloud.backend.to('GET /v1/home/sections/recent_library'),
      hasLength(1),
      reason: 'no cursor, no request',
    );
  });

  test('a failed page leaves the section as it was', () async {
    final feed = homeFixture();
    final recent =
        (feed['sections'] as List).firstWhere(
              (s) => s['id'] == 'recent_library',
            )
            as Map<String, dynamic>;
    recent
      ..['status'] = 'ok'
      ..['items'] = [item('1')]
      ..['next_cursor'] = 'c1';
    cloud.backend
      ..on('GET /v1/home', (_) => FakeReply(200, feed))
      ..on(
        'GET /v1/home/sections/recent_library',
        (_) => FakeReply.error(400, 'INVALID_HOME_CURSOR'),
      );
    await cubit.load();
    await cubit.loadMore(HomeSectionId.recentLibrary);
    final loaded = cubit.state as HomeFeedLoaded;
    expect(loaded.section(HomeSectionId.recentLibrary)!.items, hasLength(1));
    expect(loaded.loadingMore, isEmpty);
  });

  test('only a Library track is offered as playable from Home', () {
    const track = HomeItem(
      kind: HomeRefKind.track,
      id: 'x',
      title: 't',
      artists: [],
      durationMs: 1,
      hasArtwork: false,
      availability: HomeAvailability.cloudMember,
    );
    const shared = HomeItem(
      kind: HomeRefKind.sharedAsset,
      id: 'y',
      title: 't',
      artists: [],
      durationMs: 1,
      hasArtwork: false,
      availability: HomeAvailability.sharedReady,
    );
    expect(homeItemPlayableFromLibrary(track), isTrue);
    expect(
      homeItemPlayableFromLibrary(shared),
      isFalse,
      reason:
          'the contract gives a shared asset no provider identity to resolve it by',
    );
  });
}
