import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:owlsonic/core/app_router/app_router_names.dart';
import 'package:owlsonic/layers/domain/entities/catalog/catalog_models.dart';
import 'package:owlsonic/layers/domain/repositories/catalog_repository.dart';
import 'package:owlsonic/layers/presentation/features/catalog/bloc/catalog_search_cubit.dart';
import 'package:owlsonic/layers/presentation/features/catalog/bloc/catalog_track_cubit.dart';
import 'package:owlsonic/layers/presentation/features/catalog/ui/catalog_search_screen.dart';
import 'package:owlsonic/layers/presentation/features/catalog/ui/catalog_track_screen.dart';

import 'support/catalog_fixtures.dart';
import 'support/ux_harness.dart';

void main() {
  useTestLocalization();

  late FakeCatalogRepository repo;
  late CatalogSearchCubit search;

  setUp(() {
    repo = FakeCatalogRepository();
    search = CatalogSearchCubit(repository: repo);
  });
  tearDown(() => search.close());

  GoRouter router() => GoRouter(
    initialLocation: '/${AppRouterNames.catalog}',
    routes: [
      GoRoute(
        path: '/${AppRouterNames.catalog}',
        name: AppRouterNames.catalog,
        builder: (_, _) => BlocProvider.value(
          value: search,
          child: const CatalogSearchScreen(),
        ),
      ),
      GoRoute(
        path: '/${AppRouterNames.catalogTrack}/:id',
        name: AppRouterNames.catalogTrack,
        builder: (_, state) => BlocProvider(
          create: (_) => CatalogTrackCubit(
            repository: repo,
            id: state.pathParameters['id']!,
            seed: state.extra as CatalogTrack?,
          )..load(),
          child: const CatalogTrackScreen(),
        ),
      ),
      GoRoute(
        path: '/${AppRouterNames.account}',
        name: AppRouterNames.account,
        builder: (_, _) => const Scaffold(body: Text('page:account')),
      ),
    ],
  );

  Future<void> type(WidgetTester tester, String text) async {
    await tester.enterText(
      find.byKey(const ValueKey('catalog-search-field')),
      text,
    );
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> showResults(WidgetTester tester) async {
    await pumpApp(tester, router: router(), settle: false);
    await tester.pump();
    await type(tester, 'tear');
    repo.calls.last.completer.complete(
      CatalogPage(
        items: [catalogTrack('cat-1')],
        providerStatus: const [
          CatalogProviderStatus(provider: 'spotify', status: 'unavailable'),
        ],
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('results show title, artist and provider attribution', (
    tester,
  ) async {
    await showResults(tester);
    expect(find.text('Teardrop'), findsOneWidget);
    expect(find.textContaining('Massive Attack'), findsOneWidget);
    expect(find.text('via MusicBrainz'), findsOneWidget);
    expect(find.byKey(const ValueKey('catalog-partial')), findsOneWidget);
    expect(find.textContaining('Spotify'), findsOneWidget);
  });

  testWidgets('opening a result shows non-playable details and keeps the '
      'query on return; nothing is imported', (tester) async {
    await showResults(tester);
    await tester.tap(find.byKey(const ValueKey('catalog-result-cat-1')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('catalog-not-playable')), findsOneWidget);
    final play = tester.widget<ButtonStyleButton>(
      find.byKey(const ValueKey('catalog-play')),
    );
    expect(play.onPressed, isNull);
    expect(
      find.byKey(const ValueKey('catalog-source-musicbrainz')),
      findsOneWidget,
    );
    expect(repo.trackCalls, ['cat-1']);

    await tester.tap(
      find.byType(BackButton).evaluate().isEmpty
          ? find.byIcon(Icons.arrow_back)
          : find.byType(BackButton),
    );
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(
      find.byKey(const ValueKey('catalog-search-field')),
    );
    expect(field.controller!.text, 'tear');
    expect(find.text('Teardrop'), findsOneWidget);
    // Only the search call: the screens never touch a library / import path.
    expect(repo.calls, hasLength(1));
  });

  testWidgets('empty results', (tester) async {
    await pumpApp(tester, router: router(), settle: false);
    await tester.pump();
    await type(tester, 'zzz');
    repo.calls.last.completer.complete(const CatalogPage());
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('catalog-empty')), findsOneWidget);
  });

  for (final kind in CatalogFailureKind.values) {
    testWidgets('failure ${kind.name} is explained, not a crash', (
      tester,
    ) async {
      await pumpApp(tester, router: router(), settle: false);
      await tester.pump();
      await type(tester, 'abc');
      repo.calls.last.completer.completeError(CatalogException(kind));
      await tester.pumpAndSettle();
      expect(
        find.byKey(ValueKey('catalog-failure-${kind.name}')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('catalog-sign-in')),
        kind == CatalogFailureKind.accountRequired
            ? findsOneWidget
            : findsNothing,
      );
      expect(
        find.byKey(const ValueKey('catalog-retry')),
        kind == CatalogFailureKind.accountRequired
            ? findsNothing
            : findsOneWidget,
      );
    });
  }

  testWidgets('account required leads to the account flow', (tester) async {
    await pumpApp(tester, router: router(), settle: false);
    await tester.pump();
    await type(tester, 'abc');
    repo.calls.last.completer.completeError(
      const CatalogException(CatalogFailureKind.accountRequired),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('catalog-sign-in')));
    await tester.pumpAndSettle();
    expect(find.text('page:account'), findsOneWidget);
  });

  testWidgets('details fall back to the search row when refresh fails', (
    tester,
  ) async {
    repo.trackError = const CatalogException(CatalogFailureKind.offline);
    await showResults(tester);
    await tester.tap(find.byKey(const ValueKey('catalog-result-cat-1')));
    await tester.pumpAndSettle();
    expect(find.text('Teardrop'), findsOneWidget);
    expect(find.byKey(const ValueKey('catalog-not-playable')), findsOneWidget);
  });

  testWidgets('unknown track id: explained, not shown as a disabled catalog', (
    tester,
  ) async {
    repo.trackError = const CatalogException(CatalogFailureKind.trackNotFound);
    await showResults(tester);
    await tester.tap(find.byKey(const ValueKey('catalog-result-cat-1')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('catalog-failure-trackNotFound')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('catalog-play')), findsNothing);
    expect(find.byKey(const ValueKey('catalog-track-retry')), findsNothing);
  });

  testWidgets('availability from the backend is shown, never as playable', (
    tester,
  ) async {
    await showResults(tester);
    await tester.tap(find.byKey(const ValueKey('catalog-result-cat-1')));
    await tester.pumpAndSettle();
    expect(find.text('No playback'), findsOneWidget);
    expect(find.text('MusicBrainz'), findsOneWidget);
  });
}
