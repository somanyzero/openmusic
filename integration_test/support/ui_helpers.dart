// Helpers shared by the real-macOS integration tests (UI smoke, UAT resilience).

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/layers/presentation/features/desktop_shell/ui/desktop_sidebar.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/data/repositories/external_library_repository.dart';

const kEmail = String.fromEnvironment('UI_EMAIL');
const kPassword = String.fromEnvironment('UI_PASSWORD');
const kEmailD = String.fromEnvironment('UI_EMAIL_D');
const kN = String.fromEnvironment('UI_N');
const kAssetShared = String.fromEnvironment('UI_ASSET_SHARED');
const kSessionAwaiting = String.fromEnvironment('UI_SESSION_AWAITING');
const kSessionPublished = String.fromEnvironment('UI_SESSION_PUBLISHED');
const kSessionRevoked = String.fromEnvironment('UI_SESSION_REVOKED');

final uiLog = <String>[];
final uiFailed = <String>[];
final uiFrameworkErrors = <String>[];

/// The app installs its own FlutterError.onError; once it is up, errors are
/// collected and printed instead of aborting the run, so the first one is
/// visible and later steps still show what works.
void uiCollectFrameworkErrors() {
  FlutterError.onError = (details) {
    final summary = details.exceptionAsString().split('\n').first;
    uiFrameworkErrors.add(summary);
    debugPrint('UI-SMOKE ! framework error: $summary');
    final stack = '${details.stack}'.split('\n').take(7).join(' <- ');
    debugPrint('UI-SMOKE ! at: $stack');
  };
}

void uiStep(String text) {
  uiLog.add(text);
  debugPrint('UI-SMOKE ✓ $text');
}

/// Waits on the real clock and asks for a frame each round: an idle app
/// schedules none, and `tester.pump` would then wait for ever.
Future<bool> uiPumpUntil(
  WidgetTester tester,
  bool Function() done, {
  Duration timeout = const Duration(seconds: 40),
}) async {
  final end = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(end)) {
    if (done()) return true;
    WidgetsBinding.instance.scheduleFrame();
    await Future<void>.delayed(const Duration(milliseconds: 150));
  }
  return done();
}

/// Scrolls the target into view first: the window may be small.
Future<void> uiTap(WidgetTester tester, Finder finder) async {
  final there = await uiPumpUntil(
    tester,
    () => finder.evaluate().isNotEmpty,
    timeout: const Duration(seconds: 10),
  );
  if (!there) {
    throw StateError('nothing to tap: ${finder.describeMatch(Plurality.many)}');
  }
  await tester.ensureVisible(finder.first);
  await uiSettle(tester, 250);
  await tester.tap(finder.first);
}

Future<void> uiSettle(WidgetTester tester, [int ms = 400]) async {
  WidgetsBinding.instance.scheduleFrame();
  await Future<void>.delayed(Duration(milliseconds: ms));
}

Future<void> uiExpectEventually(
  WidgetTester tester,
  Finder finder, {
  String? reason,
  Duration timeout = const Duration(seconds: 40),
}) async {
  final ok = await uiPumpUntil(
    tester,
    () => finder.evaluate().isNotEmpty,
    timeout: timeout,
  );
  if (!ok) {
    final texts = find
        .byType(Text)
        .evaluate()
        .map((e) => (e.widget as Text).data)
        .whereType<String>()
        .take(60)
        .toList();
    fail(
      '${reason ?? finder.describeMatch(Plurality.one)} not found. Visible: $texts',
    );
  }
}

Finder uiKeyStartsWith(String prefix) => find.byWidgetPredicate(
  (w) => w.key is ValueKey && '${(w.key as ValueKey).value}'.startsWith(prefix),
);

Future<void> uiSidebar(WidgetTester tester, String label) async {
  // A narrow window shows icons only; the label is then the tooltip.
  final byText = find.descendant(
    of: find.byType(DesktopSidebar),
    matching: find.text(label),
  );
  final byTip = find.descendant(
    of: find.byType(DesktopSidebar),
    matching: find.byTooltip(label),
  );
  final ok = await uiPumpUntil(
    tester,
    () => byText.evaluate().isNotEmpty || byTip.evaluate().isNotEmpty,
    timeout: const Duration(seconds: 20),
  );
  if (!ok) fail('sidebar item $label not found');
  await tester.tap((byText.evaluate().isNotEmpty ? byText : byTip).first);
  await uiSettle(tester, 600);
}

/// Opens the Library's "Saved" list: a tab when the Library has tracks, the
/// list itself when it only holds saved songs.
Future<void> uiOpenSaved(WidgetTester tester) async {
  await uiSidebar(tester, 'library.title'.tr());
  final tab = find.text('owl2.library.savedTab'.tr());
  final list = find.byKey(const ValueKey('external-list'));
  await uiPumpUntil(
    tester,
    () => tab.evaluate().isNotEmpty || list.evaluate().isNotEmpty,
    timeout: const Duration(seconds: 20),
  );
  if (tab.evaluate().isNotEmpty) await uiTap(tester, tab);
}

PlayerBloc uiPlayer(WidgetTester tester) =>
    BlocProvider.of<PlayerBloc>(tester.element(find.byType(Scaffold).first));

Future<void> uiStage(String name, Future<void> Function() body) async {
  try {
    await body();
    debugPrint('UI-SMOKE ✓✓ STAGE $name');
  } on Object catch (error) {
    final text = '$error'.split('\n').take(3).join(' | ');
    uiFailed.add('$name: $text');
    debugPrint('UI-SMOKE ✗✗ STAGE $name: $text');
  }
}

Future<void> uiSignOutIfSignedIn(WidgetTester tester) async {
  await uiSidebar(tester, 'nav.account'.tr());
  final logout = find.text('cloud.logout'.tr());
  final emailField = find.byKey(const ValueKey('cloud-email'));
  final page = await uiPumpUntil(
    tester,
    () => logout.evaluate().isNotEmpty || emailField.evaluate().isNotEmpty,
    timeout: const Duration(seconds: 30),
  );
  expect(page, isTrue, reason: 'the account page');
  if (logout.evaluate().isNotEmpty) {
    await uiTap(tester, logout);
    await uiSettle(tester, 800);
  }
}

Future<void> uiSignIn(WidgetTester tester, String email) async {
  await uiExpectEventually(tester, find.byKey(const ValueKey('cloud-email')));
  final loginInstead = find.byKey(const ValueKey('cloud-login-instead'));
  if (loginInstead.evaluate().isNotEmpty) {
    await uiTap(tester, loginInstead);
    await uiSettle(tester, 300);
  }
  await tester.enterText(find.byKey(const ValueKey('cloud-email')), email);
  await tester.enterText(
    find.byKey(const ValueKey('cloud-password')),
    kPassword,
  );
  await uiTap(tester, find.byKey(const ValueKey('cloud-submit')));
  await uiExpectEventually(
    tester,
    find.text(email),
    reason: 'signed-in account page for $email',
    timeout: const Duration(seconds: 60),
  );
}

Future<List<String>> uiSavedTitles() async => [
  for (final i in await getIt<ExternalLibraryRepository>().watch().first)
    i.title,
];

Future<void> uiStopWave(WidgetTester tester) async {
  final player = uiPlayer(tester);
  if (player.state.waveSession != null) {
    player.add(PlayerWaveStopped());
    await uiPumpUntil(
      tester,
      () => player.state.waveSession == null,
      timeout: const Duration(seconds: 10),
    );
  }
}

String uiQueueShape(PlayerState s) =>
    s.queue.map((t) => t.id.startsWith('shared:') ? 'S' : 'L').join();
