import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/cloud/server_capabilities_service.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/layers/presentation/features/home/bloc/home_feed_cubit.dart';
import 'package:owlsonic/layers/presentation/features/home/ui/shared_home_sections.dart';

import 'support/fake_owlsonic_backend.dart';
import 'support/ux_harness.dart';

Map<String, dynamic> _home() =>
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

void main() {
  useTestLocalization();
  late FakeCloud cloud;
  late AccountScope scope;
  late HomeFeedCubit cubit;
  final played = <HomeItem>[];
  var enabled = true;

  setUp(() async {
    played.clear();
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

  Future<void> pump(
    WidgetTester tester, {
    Locale locale = const Locale('en'),
  }) => pumpApp(
    tester,
    locale: locale,
    home: Scaffold(
      body: SingleChildScrollView(
        child: BlocProvider.value(
          value: cubit,
          child: HomeFeedReload(
            scope: scope,
            child: HomeFeedSections(onPlay: played.add),
          ),
        ),
      ),
    ),
  );

  testWidgets('shows real sections and plays a shared asset by tap', (
    tester,
  ) async {
    cloud.backend.on('GET /v1/home', (_) => FakeReply(200, _home()));
    await tester.runAsync(cubit.load);
    await pump(tester);

    expect(find.text('NEW ON OWLSONIC'), findsOneWidget);
    expect(find.text('RECENTLY IN YOUR LIBRARY'), findsOneWidget);
    // Empty `continue_listening`, `recommended` and `popular` are not drawn.
    expect(find.text('CONTINUE LISTENING'), findsNothing);

    final shared = find.byWidgetPredicate(
      (w) =>
          w.key is ValueKey &&
          '${(w.key as ValueKey).value}'.startsWith('home-item-sharedAsset-'),
    );
    expect(shared, findsWidgets);
    await tester.tap(shared.first);
    expect(played.single.kind, HomeRefKind.sharedAsset);
  });

  testWidgets('Russian titles', (tester) async {
    cloud.backend.on('GET /v1/home', (_) => FakeReply(200, _home()));
    await tester.runAsync(cubit.load);
    await pump(tester, locale: const Locale('ru'));
    expect(find.text('НОВОЕ В OWLSONIC'), findsOneWidget);
    expect(find.text('НЕДАВНО В МЕДИАТЕКЕ'), findsOneWidget);
  });

  testWidgets('a failed feed offers a retry that loads it', (tester) async {
    cloud.backend.on(
      'GET /v1/home',
      (_) => FakeReply.error(503, 'SERVICE_UNAVAILABLE', retryable: true),
    );
    await tester.runAsync(cubit.load);
    await pump(tester);
    expect(find.byKey(const ValueKey('home-feed-failed')), findsOneWidget);

    cloud.backend.on('GET /v1/home', (_) => FakeReply(200, _home()));
    // The button calls cubit.load(); run it where real I/O can finish.
    await tester.runAsync(cubit.load);
    await tester.pump();
    expect(find.text('NEW ON OWLSONIC'), findsOneWidget);
  });

  testWidgets('server Home off and signed out draw nothing', (tester) async {
    enabled = false;
    await tester.runAsync(cubit.load);
    await pump(tester);
    expect(cubit.state, isA<HomeFeedUnavailable>());
    expect(find.byKey(const ValueKey('home-feed-sections')), findsNothing);
    expect(find.byType(TextButton), findsNothing);
  });

  testWidgets('a degraded section says so instead of showing items', (
    tester,
  ) async {
    final body = _home();
    final sections = body['sections'] as List;
    final shared =
        sections.firstWhere((s) => (s as Map)['id'] == 'shared_new') as Map;
    shared['status'] = 'degraded';
    shared['items'] = [];
    cloud.backend.on('GET /v1/home', (_) => FakeReply(200, body));
    await tester.runAsync(cubit.load);
    await pump(tester);
    expect(
      find.byKey(const ValueKey('home-section-degraded-sharedNew')),
      findsOneWidget,
    );
  });

  testWidgets(
    'account switch clears the feed and reloads for the new account',
    (tester) async {
      var calls = 0;
      cloud.backend.on('GET /v1/home', (_) {
        calls++;
        return FakeReply(200, _home());
      });
      await tester.runAsync(cubit.load);
      expect(calls, 1);
      scope.change(null);
      expect(cubit.state, isA<HomeFeedIdle>());
      await pump(tester);
      expect(find.byKey(const ValueKey('home-feed-sections')), findsNothing);

      await tester.runAsync(() async {
        scope.change('acc-b');
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      expect(calls, 2);
      expect(cubit.state, isA<HomeFeedLoaded>());
    },
  );

  testWidgets('Home found off at first loads when the server turns it on', (
    tester,
  ) async {
    cloud.backend.on('GET /v1/home', (_) => FakeReply(200, _home()));
    enabled = false;
    await tester.runAsync(cubit.load);
    expect(cubit.state, isA<HomeFeedUnavailable>());

    final caps = ValueNotifier(const CapabilitiesState.unknown());
    await pumpApp(
      tester,
      home: Scaffold(
        body: BlocProvider.value(
          value: cubit,
          child: HomeFeedReload(
            scope: scope,
            capabilities: caps,
            child: HomeFeedSections(onPlay: played.add),
          ),
        ),
      ),
    );
    enabled = true;
    await tester.runAsync(() async {
      caps.value = const CapabilitiesState(
        ServerCapabilities(
          sharedPlayback: true,
          sharedIngestion: true,
          unifiedLibrary: true,
          home: true,
          waveCandidates: true,
          syncCapabilities: {},
          limits: null,
          consentVersionRequired: 1,
          serverTime: null,
        ),
        known: true,
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    expect(cubit.state, isA<HomeFeedLoaded>());
  });

  testWidgets(
    'renders fresh platform chart section with rank badges and taps chartEntry',
    (tester) async {
      final chartHome =
          jsonDecode(
                File('test/contract/fixtures/home_with_charts.json')
                    .readAsStringSync()
                    .replaceAllMapped(
                      RegExp(r'<uuid-(\d+)>'),
                      (m) =>
                          '018f2c3a-0000-7000-8000-${m[1]!.padLeft(12, '0')}',
                    )
                    .replaceAll('<timestamp>', '2026-10-23T10:00:00Z')
                    .replaceAll('<cursor>', 'cur'),
              )
              as Map<String, dynamic>;
      cloud.backend.on('GET /v1/home', (_) => FakeReply(200, chartHome));
      await tester.runAsync(cubit.load);
      await pump(tester);

      expect(find.text('SPOTIFY TOP SONGS'), findsOneWidget);
      expect(find.text('SOUNDCLOUD TOP TRACKS'), findsOneWidget);
      expect(find.text('#1'), findsNWidgets(2));
      expect(find.text('#2'), findsNWidgets(2));

      final chartEntryCard = find.byKey(
        const ValueKey(
          'home-item-chartEntry-018f2c3a-0000-7000-8000-000000000002',
        ),
      );
      expect(chartEntryCard, findsOneWidget);
      await tester.tap(chartEntryCard);
      expect(played.single.kind, HomeRefKind.chartEntry);
      expect(played.single.providerHint?.provider, 'spotify');
    },
  );
}
