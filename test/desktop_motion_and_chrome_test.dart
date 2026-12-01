import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:owlsonic/core/app_router/app_router_names.dart';
import 'package:owlsonic/core/app_router/transitions/fade_slide_transition_page.dart';
import 'package:owlsonic/core/layout/adaptive_presentation.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/stagger_item.dart';

void main() {
  group('AppTheme desktop chrome & page transitions', () {
    testWidgets(
      'uses DesktopPageTransitionsBuilder on desktop and Cupertino on mobile',
      (tester) async {
        final builders = AppTheme.dark.pageTransitionsTheme.builders;
        expect(
          builders[TargetPlatform.macOS],
          isA<DesktopPageTransitionsBuilder>(),
        );
        expect(
          builders[TargetPlatform.windows],
          isA<DesktopPageTransitionsBuilder>(),
        );
        expect(
          builders[TargetPlatform.linux],
          isA<DesktopPageTransitionsBuilder>(),
        );
        expect(
          builders[TargetPlatform.iOS],
          isA<CupertinoPageTransitionsBuilder>(),
        );
        expect(
          builders[TargetPlatform.android],
          isA<CupertinoPageTransitionsBuilder>(),
        );
      },
    );

    testWidgets(
      'left-aligns AppBar titles with display2 typography across platforms',
      (tester) async {
        final appBarTheme = AppTheme.dark.appBarTheme;
        expect(appBarTheme.centerTitle, isFalse);
        expect(appBarTheme.scrolledUnderElevation, 0);
        expect(appBarTheme.titleTextStyle?.fontSize, AppText.display2.fontSize);
        expect(
          appBarTheme.titleTextStyle?.fontWeight,
          AppText.display2.fontWeight,
        );
      },
    );
  });

  group('DesktopTabTransitionPage & FadeSlideTransitionPage', () {
    testWidgets(
      'switching across all top-level sidebar destinations on macOS uses unified 140ms fade with zero Cupertino horizontal slides',
      (tester) async {
        final destinations = <String>[
          AppRouterNames.home,
          AppRouterNames.library,
          AppRouterNames.wave,
          AppRouterNames.history,
          AppRouterNames.importMusic,
          AppRouterNames.allPlaylists,
          AppRouterNames.settings,
          AppRouterNames.account,
        ];

        final router = GoRouter(
          initialLocation: '/home',
          routes: [
            ShellRoute(
              builder: (context, state, child) => Scaffold(body: child),
              routes: [
                for (final name in destinations)
                  GoRoute(
                    path: '/$name',
                    name: name,
                    pageBuilder: (context, state) => DesktopTabTransitionPage(
                      key: state.pageKey,
                      mobileInstant:
                          name == AppRouterNames.home ||
                          name == AppRouterNames.library ||
                          name == AppRouterNames.history,
                      child: SizedBox.expand(child: Text('tab:$name')),
                    ),
                  ),
              ],
            ),
          ],
        );
        addTearDown(router.dispose);

        await tester.pumpWidget(
          MaterialApp.router(theme: AppTheme.dark, routerConfig: router),
        );
        await tester.pumpAndSettle();
        expect(find.text('tab:${AppRouterNames.home}'), findsOneWidget);

        for (final target in [...destinations.skip(1), AppRouterNames.home]) {
          router.goNamed(target);
          // Pump mid-transition (60ms < 140ms desktopTab)
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 60));

          expect(
            find.byType(CupertinoPageTransition),
            findsNothing,
            reason:
                'Switching to $target on macOS must never trigger a horizontal CupertinoPageTransition',
          );

          final fadeFinder = find.ancestor(
            of: find.text('tab:$target'),
            matching: find.byType(FadeTransition),
          );
          expect(fadeFinder, findsWidgets);
          final fade = tester.widget<FadeTransition>(fadeFinder.first);
          expect(fade.opacity.value, greaterThan(0.0));
          expect(fade.opacity.value, lessThan(1.0));

          // Finish 140ms transition cleanly
          await tester.pump(const Duration(milliseconds: 100));
          expect(find.text('tab:$target'), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    );

    testWidgets(
      'mobileInstant tabs switch in 0ms on iOS while other routes animate normally',
      (tester) async {
        final homePage = DesktopTabTransitionPage<void>(
          mobileInstant: true,
          child: const SizedBox(),
        );
        final wavePage = DesktopTabTransitionPage<void>(
          child: const SizedBox(),
        );
        expect(homePage.transitionDuration, Duration.zero);
        expect(homePage.reverseTransitionDuration, Duration.zero);
        expect(wavePage.transitionDuration, AppAnim.normal);
        expect(wavePage.reverseTransitionDuration, AppAnim.fast);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets(
      'FadeSlideTransitionPage uses 180ms desktopPush on macOS with vertical micro-rise',
      (tester) async {
        final page = FadeSlideTransitionPage<void>(child: const Text('detail'));
        expect(page.transitionDuration, AppAnim.desktopPush);
        expect(page.reverseTransitionDuration, AppAnim.desktopPushReverse);

        final router = GoRouter(
          initialLocation: '/',
          routes: [
            GoRoute(
              path: '/',
              pageBuilder: (context, state) =>
                  DesktopTabTransitionPage(child: const Text('root')),
              routes: [
                GoRoute(
                  path: 'detail',
                  pageBuilder: (context, state) =>
                      FadeSlideTransitionPage(child: const Text('detail')),
                ),
              ],
            ),
          ],
        );
        addTearDown(router.dispose);

        await tester.pumpWidget(
          MaterialApp.router(theme: AppTheme.dark, routerConfig: router),
        );
        await tester.pumpAndSettle();

        router.go('/detail');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 60));

        expect(find.byType(CupertinoPageTransition), findsNothing);
        final slideFinder = find.ancestor(
          of: find.text('detail'),
          matching: find.byType(SlideTransition),
        );
        expect(slideFinder, findsOneWidget);
        final slide = tester.widget<SlideTransition>(slideFinder);
        expect(slide.position.value.dx, 0.0);
        expect(slide.position.value.dy, greaterThan(0.0));
        expect(slide.position.value.dy, lessThan(0.012));

        await tester.pumpAndSettle();
        expect(find.text('detail'), findsOneWidget);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    );
  });

  group('AdaptivePresentation.showSurface & StaggerItem', () {
    testWidgets(
      'AdaptivePresentation.showSurface uses ScaleTransition(0.96 -> 1.0) + FadeTransition on macOS',
      (tester) async {
        late BuildContext hostContext;
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark,
            home: Scaffold(
              body: Builder(
                builder: (context) {
                  hostContext = context;
                  return const SizedBox.expand();
                },
              ),
            ),
          ),
        );

        AdaptivePresentation.showSurface<void>(
          hostContext,
          maxWidth: 440,
          maxHeight: 520,
          builder: (_) => const SizedBox(
            width: 300,
            height: 200,
            child: Text('desktop-surface-body'),
          ),
        );

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 40));

        final scaleFinder = find.ancestor(
          of: find.text('desktop-surface-body'),
          matching: find.byType(ScaleTransition),
        );
        expect(scaleFinder, findsOneWidget);
        final scale = tester.widget<ScaleTransition>(scaleFinder);
        expect(scale.scale.value, greaterThan(0.96));
        expect(scale.scale.value, lessThan(1.0));

        await tester.pumpAndSettle();
        expect(scale.scale.value, 1.0);
        expect(find.byType(BottomSheet), findsNothing);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    );

    testWidgets(
      'AdaptivePresentation.showSurface uses modal BottomSheet on iOS',
      (tester) async {
        late BuildContext hostContext;
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark,
            home: Scaffold(
              body: Builder(
                builder: (context) {
                  hostContext = context;
                  return const SizedBox.expand();
                },
              ),
            ),
          ),
        );

        AdaptivePresentation.showSurface<void>(
          hostContext,
          builder: (_) =>
              const SizedBox(height: 200, child: Text('mobile-surface-body')),
        );

        await tester.pumpAndSettle();
        expect(find.byType(BottomSheet), findsOneWidget);
        expect(find.text('mobile-surface-body'), findsOneWidget);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets(
      'StaggerItem renders monolithically without FadeTransition delay on macOS',
      (tester) async {
        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: StaggerItem(index: 5, child: Text('desktop-row')),
            ),
          ),
        );

        // Immediately at t=0, no FadeTransition or SlideTransition wraps the row
        expect(
          find.ancestor(
            of: find.text('desktop-row'),
            matching: find.byType(FadeTransition),
          ),
          findsNothing,
        );
        expect(find.text('desktop-row'), findsOneWidget);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    );

    testWidgets('StaggerItem animates entrance with FadeTransition on iOS', (
      tester,
    ) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: StaggerItem(index: 2, child: Text('mobile-row')),
          ),
        ),
      );

      final fadeFinder = find.ancestor(
        of: find.text('mobile-row'),
        matching: find.byType(FadeTransition),
      );
      expect(fadeFinder, findsOneWidget);
      expect(tester.widget<FadeTransition>(fadeFinder).opacity.value, 0.0);

      // Advance past the 70ms stagger delay, then settle the 280ms animation
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pumpAndSettle();
      expect(tester.widget<FadeTransition>(fadeFinder).opacity.value, 1.0);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets(
      'AdaptivePresentation.showPopover anchors without darkening barrier or centered Dialog on macOS',
      (tester) async {
        late BuildContext anchorContext;
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark,
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: Padding(
                  padding: const EdgeInsets.all(40),
                  child: Builder(
                    builder: (context) {
                      anchorContext = context;
                      return const SizedBox(
                        width: 80,
                        height: 36,
                        child: Text('anchor'),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        );

        AdaptivePresentation.showPopover<void>(
          anchorContext,
          width: 320,
          maxHeight: 400,
          builder: (_) =>
              const SizedBox(height: 120, child: Text('popover-body')),
        );

        await tester.pumpAndSettle();
        expect(find.text('popover-body'), findsOneWidget);
        expect(find.byType(Dialog), findsNothing);

        // Barrier must be completely transparent so desktop workspace isn't darkened
        final barriers = tester.widgetList<ModalBarrier>(
          find.byType(ModalBarrier),
        );
        expect(barriers.any((b) => b.color != null && b.color!.a > 0), isFalse);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    );
  });
}
