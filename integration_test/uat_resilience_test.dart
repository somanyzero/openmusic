// REAL macOS resilience run: the production app against the isolated backend
// while the backend / object storage are frozen and thawed, the signed URL
// lifetime passes, accounts switch under playback, and the app is killed and
// restarted. Phases (UAT_PHASE): main | restore1 | restore2. See
// tool/uat/run_resilience.sh. Fault injection goes through
// tool/uat/chaos_server.py (the sandboxed app cannot signal processes).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/network/owlsonic/auth_session.dart';
import 'package:owlsonic/layers/presentation/features/desktop_shell/ui/desktop_sidebar.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/main.dart' as app;
import 'package:path_provider/path_provider.dart';

import 'support/ui_helpers.dart';

const _phase = String.fromEnvironment('UAT_PHASE', defaultValue: 'main');
const _chaosPort = String.fromEnvironment('UAT_CHAOS_PORT');
const _chaosToken = String.fromEnvironment('UAT_CHAOS_TOKEN');
const _ttlSeconds = int.fromEnvironment('UAT_URL_TTL', defaultValue: 15);

Future<void> _chaos(String action) async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(
      Uri.parse('http://127.0.0.1:$_chaosPort/do/$_chaosToken/$action'),
    );
    final response = await request.close();
    await response.drain<void>();
    expect(response.statusCode, 200, reason: 'chaos action $action');
  } finally {
    client.close(force: true);
  }
}

Future<void> _boot(WidgetTester tester, {String? signInAs}) async {
  final alive = Timer.periodic(
    const Duration(seconds: 30),
    (t) => debugPrint('UI-SMOKE . alive ${t.tick * 30}s'),
  );
  addTearDown(alive.cancel);
  unawaited(app.main());
  await uiSettle(tester, 2000);
  uiCollectFrameworkErrors();
  final welcome = find.byKey(const ValueKey('welcome-have-account'));
  final shell = find.byType(DesktopSidebar);
  final up = await uiPumpUntil(
    tester,
    () => welcome.evaluate().isNotEmpty || shell.evaluate().isNotEmpty,
    timeout: const Duration(seconds: 60),
  );
  expect(up, isTrue, reason: 'the app shows its first screen');
  if (signInAs == null) return;
  if (welcome.evaluate().isNotEmpty) {
    await uiTap(tester, welcome);
    await uiSettle(tester, 500);
    await uiSignIn(tester, signInAs);
    return;
  }
  await uiSidebar(tester, 'nav.account'.tr());
  final mine = find.text(signInAs);
  final logout = find.text('cloud.logout'.tr());
  final field = find.byKey(const ValueKey('cloud-email'));
  await uiPumpUntil(
    tester,
    () =>
        mine.evaluate().isNotEmpty ||
        logout.evaluate().isNotEmpty ||
        field.evaluate().isNotEmpty,
    timeout: const Duration(seconds: 30),
  );
  if (mine.evaluate().isNotEmpty) return; // the right account is already in
  if (logout.evaluate().isNotEmpty) {
    await uiTap(tester, logout);
    await uiSettle(tester, 800);
  }
  await uiSignIn(tester, signInAs);
}

Future<File> _stateFile() async =>
    File('${(await getApplicationDocumentsDirectory()).path}/uat_restore.json');

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  if (_phase == 'restore1') {
    testWidgets('restart 1/2: play, queue, then the app is killed', (
      tester,
    ) async {
      await _boot(tester, signInAs: kEmail);
      await uiSidebar(tester, 'nav.home'.tr());
      await uiStopWave(tester);
      final card = find.byKey(
        const ValueKey('home-item-sharedAsset-$kAssetShared'),
      );
      await uiExpectEventually(
        tester,
        card,
        timeout: const Duration(seconds: 60),
      );
      await uiTap(tester, card);
      final player = uiPlayer(tester);
      expect(
        await uiPumpUntil(
          tester,
          () => player.state.isPlaying,
          timeout: const Duration(seconds: 40),
        ),
        isTrue,
      );
      // A Library song and two more shared songs behind the current one.
      await uiSidebar(tester, 'waveSession.title'.tr());
      await uiTap(tester, find.byKey(const ValueKey('wave-mode-balanced')));
      await uiTap(tester, find.byKey(const ValueKey('wave-card-start')));
      expect(
        await uiPumpUntil(
          tester,
          () =>
              player.state.waveSession != null &&
              player.state.queue.length >= 3 &&
              player.state.isPlaying,
          timeout: const Duration(seconds: 120),
        ),
        isTrue,
        reason: 'a mixed Wave is playing',
      );
      await uiSettle(
        tester,
        6000,
      ); // the session is written shortly after changes
      final saved = {
        'ids': [for (final t in player.state.queue) t.id],
        'current': player.state.currentTrack!.id,
        'shape': uiQueueShape(player.state),
      };
      (await _stateFile()).writeAsStringSync(jsonEncode(saved));
      debugPrint(
        'UI-SMOKE ✓ restart 1/2: playing "${player.state.currentTrack?.title}", queue shape ${saved['shape']}; the app is now killed mid-playback',
      );
    });
    return;
  }

  if (_phase == 'restore2') {
    testWidgets('restart 2/2: session, queue and unsaved items come back', (
      tester,
    ) async {
      final saved =
          jsonDecode((await _stateFile()).readAsStringSync())
              as Map<String, dynamic>;
      await _boot(tester); // no sign-in: the session must be restored
      expect(
        find.byKey(const ValueKey('welcome-have-account')),
        findsNothing,
        reason: 'no welcome step: signed in',
      );
      expect(
        getIt<AuthSession>().isSignedIn,
        isTrue,
        reason: 'the session was restored',
      );
      uiStep(
        'restart 2/2: the app came back signed in, without the welcome step',
      );
      final player = uiPlayer(tester);
      final ids = (saved['ids'] as List).cast<String>();
      final restored = await uiPumpUntil(
        tester,
        () =>
            player.state.queue.length >= ids.length &&
            player.state.currentTrack != null,
        timeout: const Duration(seconds: 60),
      );
      expect(restored, isTrue, reason: 'the queue came back');
      final now = [for (final t in player.state.queue) t.id];
      uiStep(
        'restart 2/2: queue ${uiQueueShape(player.state)} (was ${saved['shape']}), current ${player.state.currentTrack?.id == saved['current'] ? 'same' : 'different'}',
      );
      expect(
        now.take(ids.length).toList(),
        ids,
        reason: 'same items in the same order, unsaved ones included',
      );
      expect(player.state.currentTrack!.id, saved['current']);
      expect(
        player.state.queue.any((t) => t.id.startsWith('shared:')),
        isTrue,
        reason: 'an unsaved shared item survived the restart',
      );
      // The restored shared item resolves again and plays.
      if (!player.state.isPlaying) player.add(PlayerPlayPauseToggled());
      final plays = await uiPumpUntil(
        tester,
        () =>
            player.state.isPlaying &&
            player.state.position > const Duration(milliseconds: 500),
        timeout: const Duration(seconds: 40),
      );
      expect(plays, isTrue, reason: 'the restored queue plays');
      uiStep(
        'restart 2/2: the restored queue plays again (position ${player.state.position})',
      );
    });
    return;
  }

  testWidgets('resilience: outages, URL lifetime, account switch', (
    tester,
  ) async {
    await _boot(tester, signInAs: kEmail);
    await uiSidebar(tester, 'nav.home'.tr());
    await uiStopWave(tester);
    final player = uiPlayer(tester);
    final card = find.byKey(
      const ValueKey('home-item-sharedAsset-$kAssetShared'),
    );

    await uiStage('U1 playback after the signed URL lifetime', () async {
      await uiExpectEventually(
        tester,
        card,
        timeout: const Duration(seconds: 60),
      );
      await uiTap(tester, card);
      expect(await uiPumpUntil(tester, () => player.state.isPlaying), isTrue);
      player.add(PlayerPlayPauseToggled());
      await uiPumpUntil(
        tester,
        () => !player.state.isPlaying,
        timeout: const Duration(seconds: 5),
      );
      await uiSettle(tester, (_ttlSeconds + 5) * 1000);
      player.add(PlayerSeeked(const Duration(seconds: 1)));
      player.add(PlayerPlayPauseToggled());
      expect(
        await uiPumpUntil(
          tester,
          () =>
              player.state.isPlaying &&
              player.state.position > const Duration(milliseconds: 1500),
          timeout: const Duration(seconds: 40),
        ),
        isTrue,
        reason: 'seeking and playing after the URL lifetime works',
      );
      uiStep(
        'U1: after ${_ttlSeconds + 5}s (URL lifetime ${_ttlSeconds}s) seek + play continued at ${player.state.position}',
      );
    });

    await uiStage('U2 object storage (MinIO) unavailable then back', () async {
      final others = uiKeyStartsWith('home-item-sharedAsset-');
      await uiExpectEventually(
        tester,
        others,
        timeout: const Duration(seconds: 30),
      );
      final keys = [
        for (final e in others.evaluate())
          '${(e.widget.key as ValueKey).value}',
      ].where((k) => !k.endsWith(kAssetShared)).toList();
      expect(keys, isNotEmpty);
      await _chaos('pause-minio');
      try {
        await uiTap(tester, find.byKey(ValueKey(keys.first)));
        await uiSettle(tester, 12000);
        debugPrint(
          'UI-SMOKE ? U2 during outage: playing=${player.state.isPlaying} loading=${player.state.isLoading} error=${player.state.error != null}',
        );
        // The app must stay usable while storage hangs.
        await uiSidebar(tester, 'library.title'.tr());
        expect(find.byType(DesktopSidebar), findsOneWidget);
        uiStep(
          'U2: during the storage outage the app stayed responsive (navigated to Library)',
        );
      } finally {
        await _chaos('resume-minio');
      }
      await uiSidebar(tester, 'nav.home'.tr());
      await uiTap(tester, find.byKey(ValueKey(keys.first)));
      expect(
        await uiPumpUntil(
          tester,
          () =>
              player.state.isPlaying &&
              player.state.position > const Duration(milliseconds: 800),
          timeout: const Duration(seconds: 60),
        ),
        isTrue,
        reason: 'playing the same song again works once storage is back',
      );
      uiStep(
        'U2: storage back: the song plays (position ${player.state.position})',
      );
    });

    await uiStage('U3 backend unresponsive (no connection) then back', () async {
      await uiOpenSaved(tester);
      final titles = await uiSavedTitles();
      expect(titles, isNotEmpty);
      await _chaos('pause-api');
      try {
        await uiSidebar(tester, 'nav.home'.tr());
        await uiSettle(tester, 4000);
        // Local content stays: Library tracks and Saved come from the local database.
        await uiOpenSaved(tester);
        await uiExpectEventually(
          tester,
          find.text(titles.first),
          reason: 'saved songs stay visible offline',
        );
        uiStep(
          'U3: with the backend frozen the Saved list still shows ${titles.length} songs from the local database',
        );
        await uiSidebar(tester, 'nav.home'.tr());
        final failed = find.byKey(const ValueKey('home-feed-failed'));
        final shown = await uiPumpUntil(
          tester,
          () => failed.evaluate().isNotEmpty,
          timeout: const Duration(seconds: 100),
        );
        debugPrint(
          'UI-SMOKE ? U3 Home failure state shown while frozen: $shown',
        );
      } finally {
        await _chaos('resume-api');
      }
      final retry = find.byKey(const ValueKey('home-feed-retry'));
      if (retry.evaluate().isNotEmpty) await uiTap(tester, retry);
      await uiExpectEventually(
        tester,
        card,
        reason: 'Home sections after the backend is back',
        timeout: const Duration(seconds: 90),
      );
      uiStep('U3: backend back: Home sections loaded again');
    });

    await uiStage('U4 account switch during playback', () async {
      await uiSidebar(tester, 'nav.allPlaylists'.tr());
      await uiTap(tester, find.text('UI Smoke Mixed $kN'));
      await uiTap(tester, find.text('UI Smoke Own Song $kN'));
      expect(
        await uiPumpUntil(
          tester,
          () =>
              player.state.isPlaying &&
              (player.state.currentTrack?.title ?? '').contains(
                'UI Smoke Own Song',
              ),
          timeout: const Duration(seconds: 40),
        ),
        isTrue,
      );
      final playingTitle = player.state.currentTrack!.title;
      await uiSignOutIfSignedIn(tester);
      await uiSignIn(tester, kEmailD);
      await uiSettle(tester, 3000);
      final leaked = player.state.queue
          .where((t) => t.title.contains(' $kN') && !t.id.startsWith('shared:'))
          .toList();
      debugPrint(
        'UI-SMOKE ? U4 after the switch: playing=${player.state.isPlaying} current=${player.state.currentTrack?.title} queue=${player.state.queue.length}',
      );
      expect(
        leaked,
        isEmpty,
        reason:
            'account B\'s private songs ("$playingTitle") must not stay in the queue for account D',
      );
      uiStep(
        'U4: after switching to the other account no private song of the first account stays queued or playing',
      );
    });

    debugPrint('UI-SMOKE framework errors: ${uiFrameworkErrors.length}');
    for (final f in uiFailed) {
      debugPrint('UI-SMOKE FAILED $f');
    }
    debugPrint(
      'UI-SMOKE RESULT passed=${uiLog.length} stages-failed=${uiFailed.length}',
    );
    expect(uiFailed, isEmpty, reason: 'stages failed');
  });
}
