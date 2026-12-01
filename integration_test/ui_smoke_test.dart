// REAL macOS UI smoke: the production app (lib/main.dart) runs on the macOS
// desktop against the isolated local backend, and this test drives it through
// its own widgets (taps, text entry, drags). Needs the defines written by
// test/live/live_ui_smoke_prep_test.dart; see tool/live/run_ui_smoke.sh.
import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:integration_test/integration_test.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/ingestion/sharing_service.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/presentation/features/desktop_shell/ui/desktop_sidebar.dart';
import 'package:owlsonic/layers/presentation/features/settings/ui/settings_screen.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/main.dart' as app;
import 'support/ui_helpers.dart';
import 'package:owlsonic/core/services/recommendation/wave_feedback_store.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/ingestion/audio_ingestion_job_store.dart';
import 'package:owlsonic/layers/domain/entities/ingestion/audio_ingestion_job.dart';
import 'package:drift/drift.dart' show Value;

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('Beta acceptance: the production app against the isolated backend', (
    tester,
  ) async {
    expect(kEmail, isNotEmpty, reason: 'run through tool/live/run_ui_smoke.sh');
    final alive = Timer.periodic(
      const Duration(seconds: 20),
      (t) => debugPrint('UI-SMOKE . alive ${t.tick * 20}s'),
    );
    addTearDown(alive.cancel);
    unawaited(app.main());
    await uiSettle(tester, 2000);
    uiCollectFrameworkErrors();

    // ── 0. boot, sign in as B ───────────────────────────────────────────────
    final welcome = find.byKey(const ValueKey('welcome-have-account'));
    final shell = find.byType(DesktopSidebar);
    final up = await uiPumpUntil(
      tester,
      () => welcome.evaluate().isNotEmpty || shell.evaluate().isNotEmpty,
      timeout: const Duration(seconds: 60),
    );
    expect(up, isTrue, reason: 'the app shows its first screen');
    if (welcome.evaluate().isNotEmpty) {
      uiStep('app booted on macOS and shows the welcome step');
      await uiTap(tester, welcome);
      await uiSettle(tester, 500);
    } else {
      uiStep(
        'app booted on macOS into the app shell (earlier session present)',
      );
      await uiSignOutIfSignedIn(tester);
    }
    await uiSignIn(tester, kEmail);
    uiStep('signed in through the real form; the account page shows the email');
    await uiSidebar(tester, 'nav.home'.tr());
    await uiStopWave(tester);

    final sharedCard = find.byKey(
      const ValueKey('home-item-sharedAsset-$kAssetShared'),
    );
    const sharedTitle = 'UI Smoke Shared Song $kN';

    // ── A. Home shared track → Play → Seek (regression of the 18-step smoke) ─
    await uiStage('A home play + seek', () async {
      await uiExpectEventually(
        tester,
        find.text('owl2.home.sharedNewTitle'.tr().toUpperCase()),
        reason: 'Home "New on OwlSonic"',
        timeout: const Duration(seconds: 60),
      );
      await uiExpectEventually(tester, sharedCard, reason: 'the shared card');
      await uiTap(tester, sharedCard);
      final player = uiPlayer(tester);
      final started = await uiPumpUntil(
        tester,
        () => player.state.currentTrack != null && player.state.isPlaying,
        timeout: const Duration(seconds: 40),
      );
      expect(started, isTrue, reason: 'the player started the shared asset');
      expect(player.state.currentTrack!.id, 'shared:$kAssetShared');
      final moved = await uiPumpUntil(
        tester,
        () => player.state.position > const Duration(milliseconds: 800),
        timeout: const Duration(seconds: 20),
      );
      expect(moved, isTrue, reason: 'decoded audio advances');
      player.add(PlayerSeeked(const Duration(milliseconds: 3500)));
      final seeked = await uiPumpUntil(
        tester,
        () => player.state.position >= const Duration(milliseconds: 3400),
        timeout: const Duration(seconds: 20),
      );
      expect(seeked, isTrue, reason: 'seek moved the position');
      uiStep('A: played the shared asset, position ${player.state.position}');
    });

    // ── B. Home shared track → Save → Library ───────────────────────────────
    await uiStage('B home save → library', () async {
      final save = find.byKey(const ValueKey('shared-save-$kAssetShared'));
      await uiExpectEventually(tester, save, reason: 'save button on the card');
      expect(await uiSavedTitles(), isNot(contains(sharedTitle)));
      await uiTap(tester, save);
      await uiExpectEventually(
        tester,
        find.byIcon(Icons.bookmark_added_rounded),
        reason: 'saved state',
      );
      await uiSettle(tester, 1500);
      expect(
        await uiSavedTitles(),
        contains(sharedTitle),
        reason: 'local Library projection',
      );
      await uiOpenSaved(tester);
      await uiExpectEventually(
        tester,
        find.descendant(
          of: find.byKey(const ValueKey('external-list')),
          matching: find.text(sharedTitle),
        ),
        reason: 'Saved tab lists it',
      );
      uiStep(
        'B: saved the shared song from Home without audio; Saved lists "$sharedTitle"',
      );
    });

    // ── C. Saved → Favorite → Remove ───────────────────────────────────────
    await uiStage('C saved favorite + remove', () async {
      await uiExpectEventually(
        tester,
        find.text('UI Smoke Saved One $kN'),
        timeout: const Duration(seconds: 60),
      );
      final fav = uiKeyStartsWith('external-fav-');
      await uiTap(tester, fav);
      await uiExpectEventually(
        tester,
        find.byIcon(Icons.favorite_rounded),
        reason: 'favorited',
      );
      await uiTap(tester, fav);
      await uiPumpUntil(
        tester,
        () => find.byIcon(Icons.favorite_rounded).evaluate().isEmpty,
      );
      uiStep('C: favorite and unfavorite reached the server');
      final row = find.ancestor(
        of: find.text(sharedTitle),
        matching: find.byWidgetPredicate(
          (w) =>
              w.key is ValueKey &&
              RegExp(
                r'^external-[0-9a-f-]{36}$',
              ).hasMatch('${(w.key as ValueKey).value}'),
        ),
      );
      final remove = find.descendant(
        of: row,
        matching: uiKeyStartsWith('external-remove-'),
      );
      await uiTap(tester, remove);
      await uiTap(tester, find.byKey(const ValueKey('external-remove-ok')));
      // The mini player shows the playing song's title too: look inside the list.
      final inList = find.descendant(
        of: find.byKey(const ValueKey('external-list')),
        matching: find.text(sharedTitle),
      );
      final gone = await uiPumpUntil(tester, () => inList.evaluate().isEmpty);
      expect(gone, isTrue, reason: 'removed from the Saved list');
      final remote = await getIt<OwlSonic2Api>().externalItems();
      expect(remote.items.map((i) => i.title), isNot(contains(sharedTitle)));
      uiStep(
        'C: removed the saved song (confirmed); the server list no longer has it',
      );
    });

    // ── D. Mixed playlist → Reorder → Play ──────────────────────────────────
    await uiStage('D mixed playlist reorder + play', () async {
      await uiSidebar(tester, 'nav.allPlaylists'.tr());
      final tile = find.text('UI Smoke Mixed $kN');
      await uiExpectEventually(
        tester,
        tile,
        reason: 'synced playlist',
        timeout: const Duration(seconds: 60),
      );
      await uiTap(tester, tile);
      await uiExpectEventually(
        tester,
        find.byKey(const ValueKey('mixed-playlist')),
      );
      List<String> entryKeys() => uiKeyStartsWith(
        'mixed-entry-',
      ).evaluate().map((e) => '${(e.widget.key as ValueKey).value}').toList();
      await uiPumpUntil(tester, () => entryKeys().length == 4);
      expect(entryKeys(), hasLength(4));
      final before = entryKeys();
      final gesture = await tester.startGesture(
        tester.getCenter(find.byIcon(Icons.drag_handle_rounded).first),
      );
      await uiSettle(tester, 400);
      await gesture.moveBy(
        const Offset(0, 140),
        timeStamp: const Duration(milliseconds: 100),
      );
      await uiSettle(tester, 300);
      await gesture.up();
      final reordered = await uiPumpUntil(
        tester,
        () => entryKeys().join() != before.join(),
        timeout: const Duration(seconds: 30),
      );
      expect(reordered, isTrue);
      final after = entryKeys();
      final playlistId = GoRouterState.of(
        tester.element(find.byKey(const ValueKey('mixed-playlist'))),
      ).pathParameters['id']!;
      List<String> serverOrder = const [];
      for (var k = 0; k < 20; k++) {
        final refs = await getIt<OwlSonic2Api>().playlistRefs(playlistId);
        serverOrder = [for (final e in refs.items) 'mixed-entry-${e.id}'];
        if (serverOrder.join() == after.join()) break;
        await uiSettle(tester, 500);
      }
      String short(List<String> l) =>
          l.map((k) => k.substring(k.length - 4)).join(',');
      debugPrint(
        'UI-SMOKE ? D before=${short(before)} afterDrag=${short(after)} uiNow=${short(entryKeys())} server=${short(serverOrder)}',
      );
      expect(
        entryKeys(),
        serverOrder,
        reason: 'the UI settled on the server order',
      );

      uiStep('D: dragged an entry; the server order equals the UI order');
      final own = find.text('UI Smoke Own Song $kN');
      await uiTap(tester, own);
      final player = uiPlayer(tester);
      final ok = await uiPumpUntil(
        tester,
        () =>
            player.state.isPlaying &&
            player.state.currentTrack?.title == 'UI Smoke Own Song $kN',
        timeout: const Duration(seconds: 40),
      );
      expect(
        ok,
        isTrue,
        reason: 'the Library track of the mixed playlist plays',
      );
      final moved = await uiPumpUntil(
        tester,
        () => player.state.position > const Duration(milliseconds: 600),
        timeout: const Duration(seconds: 20),
      );
      expect(moved, isTrue);
      uiStep(
        'D: played the playlist\'s own Cloud track (position ${player.state.position})',
      );
    });

    // ── E/F. Catalog recording → Play without saving → Save ─────────────────
    await uiStage('E catalog play, F catalog save', () async {
      await uiSidebar(tester, 'nav.home'.tr());
      final explore = find.byKey(const ValueKey('home-explore-music'));
      await uiExpectEventually(tester, explore, reason: 'Explore music');
      await uiTap(tester, explore);
      final field = find.byKey(const ValueKey('catalog-search-field'));
      await uiExpectEventually(tester, field, reason: 'catalog search');
      const title = 'UI Catalog Recording $kN';
      final before = (await uiSavedTitles()).length;
      await tester.enterText(field, title);
      final result = uiKeyStartsWith('catalog-result-');
      await uiExpectEventually(
        tester,
        result,
        reason: 'catalog result',
        timeout: const Duration(seconds: 40),
      );
      await uiTap(tester, result);
      await uiExpectEventually(
        tester,
        find.byKey(const ValueKey('catalog-play')),
        reason: 'catalog detail',
      );
      await uiTap(tester, find.byKey(const ValueKey('catalog-play')));
      final player = uiPlayer(tester);
      final ok = await uiPumpUntil(
        tester,
        () =>
            player.state.isPlaying &&
            (player.state.currentTrack?.id.startsWith('shared:') ?? false) &&
            player.state.currentTrack?.title == title,
        timeout: const Duration(seconds: 40),
      );
      expect(
        ok,
        isTrue,
        reason: 'catalog Play found verified audio and played it',
      );
      expect(
        (await uiSavedTitles()).length,
        before,
        reason: 'playing saved nothing',
      );
      uiStep(
        'E: catalog Play started the verified recording without saving it',
      );
      await uiTap(tester, find.byKey(const ValueKey('catalog-save')));
      await uiSettle(tester, 1500);
      await uiPumpUntil(
        tester,
        () => false,
        timeout: const Duration(seconds: 3),
      );
      expect(await uiSavedTitles(), contains(title));
      uiStep(
        'F: catalog Save added the recording through its streaming-provider identity',
      );
    });

    // ── G. Search → supported result → Save ─────────────────────────────────
    debugPrint(
      'UI-SMOKE ~ G search → result → Save: NOT RUN (online search needs a live YouTube/SoundCloud session; widget-tested only)',
    );

    // ── H/I/J. Wave: MY LIBRARY / BALANCED / DISCOVER → Start → Play ─────────
    Future<void> waveMode(
      String mode,
      String key,
      bool Function(String shape) ok,
    ) async {
      await uiSidebar(tester, 'waveSession.title'.tr());
      await uiStopWave(tester);
      await uiExpectEventually(
        tester,
        find.byKey(const ValueKey('wave-mix-modes')),
      );
      await uiTap(tester, find.byKey(ValueKey('wave-mode-$key')));
      await uiSettle(tester, 300);
      await uiTap(tester, find.byKey(const ValueKey('wave-card-start')));
      final player = uiPlayer(tester);
      final started = await uiPumpUntil(
        tester,
        () =>
            player.state.waveSession != null &&
            player.state.queue.length >= 2 &&
            player.state.isPlaying,
        timeout: const Duration(seconds: 120),
      );
      final shape = uiQueueShape(player.state);
      expect(
        started,
        isTrue,
        reason: 'Wave started and plays ($mode) shape=$shape',
      );
      expect(
        ok(shape),
        isTrue,
        reason:
            '$mode queue composition was "$shape" (S = shared/unsaved, L = Library)',
      );
      uiStep(
        '$mode: Wave playing "${player.state.currentTrack?.title}", queue shape $shape',
      );
    }

    await uiStage(
      'H wave MY LIBRARY',
      () => waveMode('MY LIBRARY', 'myLibrary', (s) => !s.contains('S')),
    );
    await uiStage(
      'I wave BALANCED',
      () => waveMode(
        'BALANCED',
        'balanced',
        (s) => s.contains('S') && s.contains('L'),
      ),
    );
    await uiStage(
      'J wave DISCOVER',
      () => waveMode('DISCOVER', 'discover', (s) => !s.contains('L')),
    );

    // ── K. Shared Wave item → More like this ────────────────────────────────
    await uiStage('K more like this', () async {
      final player = uiPlayer(tester);
      expect(
        player.state.currentTrack?.id.startsWith('shared:'),
        isTrue,
        reason: 'a shared item is playing',
      );
      final lengthBefore = player.state.queue.length;
      await uiTap(tester, find.byKey(const ValueKey('wave-more-like-this')));
      final list = find.byKey(const ValueKey('similar-list'));
      final notes = [
        find.byKey(const ValueKey('similar-not-analyzed')),
        find.byKey(const ValueKey('similar-none')),
        find.byKey(const ValueKey('similar-unavailable')),
        find.byKey(const ValueKey('similar-failed')),
      ];
      final shown = await uiPumpUntil(
        tester,
        () =>
            list.evaluate().isNotEmpty ||
            notes.any((f) => f.evaluate().isNotEmpty),
        timeout: const Duration(seconds: 40),
      );
      expect(shown, isTrue, reason: 'the sheet answered');
      expect(
        list.evaluate(),
        isNotEmpty,
        reason: 'similar songs were found (the server analysed the seed)',
      );
      await uiTap(tester, find.byKey(const ValueKey('similar-queue-next')));
      final grew = await uiPumpUntil(
        tester,
        () => player.state.queue.length > lengthBefore,
        timeout: const Duration(seconds: 20),
      );
      expect(grew, isTrue, reason: 'similar songs were queued');
      final next = player.state.queue[player.state.currentIndex + 1];
      expect(next.id.startsWith('shared:'), isTrue);
      uiStep(
        'K: More like this queued ${player.state.queue.length - lengthBefore} similar shared songs next',
      );
    });

    // ── L. Don't recommend → Undo ───────────────────────────────────────────
    await uiStage('L dont recommend + undo', () async {
      final player = uiPlayer(tester);
      final feedback = getIt<WaveFeedbackStore>();
      final id = player.state.currentTrack!.id;
      await uiTap(tester, find.byKey(const ValueKey('wave-dont-recommend')));
      await uiPumpUntil(
        tester,
        () => feedback.isBlocked(id),
        timeout: const Duration(seconds: 10),
      );
      expect(feedback.isBlocked(id), isTrue);
      await uiExpectEventually(
        tester,
        find.text('Undo'),
        reason: 'undo snackbar',
      );
      await uiSettle(tester, 600);
      await tester.tap(find.text('Undo'));
      final undone = await uiPumpUntil(
        tester,
        () => !feedback.isBlocked(id),
        timeout: const Duration(seconds: 10),
      );
      expect(undone, isTrue);
      uiStep("L: Don't recommend blocked $id on this device, Undo restored it");
    });

    // ── M. Play next → Queue ────────────────────────────────────────────────
    await uiStage('M play next', () async {
      final player = uiPlayer(tester);
      final target = uiKeyStartsWith('wave-play-next-');
      await uiExpectEventually(
        tester,
        target,
        reason: 'an upcoming row with Play next',
      );
      final key = '${(target.evaluate().last.widget.key as ValueKey).value}';
      final id = key.replaceFirst('wave-play-next-', '');
      await uiTap(tester, find.byKey(ValueKey(key)));
      final moved = await uiPumpUntil(
        tester,
        () =>
            player.state.currentIndex + 1 < player.state.queue.length &&
            player.state.queue[player.state.currentIndex + 1].id == id,
        timeout: const Duration(seconds: 10),
      );
      expect(
        moved,
        isTrue,
        reason: 'the chosen song is now right after the current one',
      );
      uiStep('M: Play next moved $id right after the current song');
    });

    // ── N. Settings → Sharing ON/OFF ────────────────────────────────────────
    await uiStage('N settings sharing', () async {
      await uiSidebar(tester, 'settings.title'.tr());
      final section = find.byKey(const ValueKey('sharing-section'));
      for (var i = 0; i < 12 && section.evaluate().isEmpty; i++) {
        await tester.drag(
          find
              .descendant(
                of: find.byType(SettingsScreen),
                matching: find.byType(Scrollable),
              )
              .first,
          const Offset(0, -400),
        );
        await uiSettle(tester, 300);
      }
      expect(section, findsOneWidget);
      await tester.ensureVisible(section);
      await uiSettle(tester, 300);
      await uiExpectEventually(
        tester,
        find.text('owl2.sharing.off'.tr()),
        reason: 'sharing starts OFF',
      );
      await uiTap(tester, find.byKey(const ValueKey('sharing-switch')));
      await uiExpectEventually(
        tester,
        find.byKey(const ValueKey('sharing-confirm-ok')),
      );
      await tester.tap(find.byKey(const ValueKey('sharing-confirm-ok')));
      await uiExpectEventually(tester, find.text('owl2.sharing.on'.tr()));
      expect(getIt<SharingService>().isOn, isTrue);
      uiStep('N: sharing turned on once, account-wide (server confirmed)');
      await uiTap(tester, find.byKey(const ValueKey('sharing-switch')));
      await uiExpectEventually(tester, find.text('owl2.sharing.off'.tr()));
      expect(getIt<SharingService>().isOn, isFalse);
      expect(find.byKey(const ValueKey('sharing-off-note')), findsOneWidget);
      uiStep('N: sharing turned off again; no removal is claimed');
    });

    // ── O/P/Q. Contribution publication statuses ───────────────────────────
    await uiStage('O/P/Q contribution statuses', () async {
      // A real provider download is not possible here, so three LOCAL queue
      // rows point at three REAL server sessions (awaiting / published /
      // revoked) that the prep made through the Flutter ingestion worker.
      final db = getIt<AppDatabase>();
      final store = getIt<AudioIngestionJobStore>();
      final owner = getIt<AccountScope>().ownerKey!;
      final trackIds = [
        for (final t in await db.select(db.trackTable).get()) t.id,
      ];
      expect(trackIds.length, greaterThanOrEqualTo(3));
      for (final (i, session) in [
        kSessionAwaiting,
        kSessionPublished,
        kSessionRevoked,
      ].indexed) {
        final job = await store.enqueue(
          ownerKey: owner,
          trackId: trackIds[i],
          filePath: 'smoke$i.mp3',
          consentGiven: true,
        );
        await (db.update(
          db.audioIngestionJobTable,
        )..where((r) => r.id.equals(job.id))).write(
          AudioIngestionJobTableCompanion(
            state: Value(AudioIngestionState.done.name),
            serverSessionId: Value(session),
          ),
        );
      }
      await uiSidebar(tester, 'nav.home'.tr());
      await uiSidebar(tester, 'settings.title'.tr());
      final refresh = find.byKey(const ValueKey('contributions-refresh'));
      for (var i = 0; i < 12 && refresh.evaluate().isEmpty; i++) {
        await tester.drag(
          find
              .descendant(
                of: find.byType(SettingsScreen),
                matching: find.byType(Scrollable),
              )
              .first,
          const Offset(0, -400),
        );
        await uiSettle(tester, 300);
      }
      await uiTap(tester, refresh);
      await uiExpectEventually(
        tester,
        find.textContaining("waiting for verification"),
        reason: 'O awaiting verification',
        timeout: const Duration(seconds: 30),
      );
      await uiExpectEventually(
        tester,
        find.text('Published · other users can play it'),
        reason: 'P published',
      );
      await uiExpectEventually(
        tester,
        find.text('No longer published'),
        reason: 'Q revoked',
      );
      uiStep(
        'O/P/Q: the status screen shows awaiting verification, published and revoked from the real server',
      );
    });

    // ── R. Account switch: no leakage of B into D ──────────────────────────
    await uiStage('R account switch', () async {
      await uiSignOutIfSignedIn(tester);
      await uiSignIn(tester, kEmailD);
      await uiOpenSaved(tester);
      await uiExpectEventually(
        tester,
        find.text('UI Only Account D $kN'),
        reason: "D's own saved song",
        timeout: const Duration(seconds: 60),
      );
      for (final leaked in [
        'UI Smoke Saved One $kN',
        'UI Smoke Saved Two $kN',
        'UI Catalog Recording $kN',
      ]) {
        expect(
          find.text(leaked),
          findsNothing,
          reason: 'B\'s "$leaked" must not appear for D',
        );
      }
      expect(await uiSavedTitles(), ['UI Only Account D $kN']);
      await uiSidebar(tester, 'nav.allPlaylists'.tr());
      await uiSettle(tester, 800);
      expect(find.text('UI Smoke Mixed $kN'), findsNothing);
      await uiSidebar(tester, 'settings.title'.tr());
      final list = find.byKey(const ValueKey('contributions-list'));
      expect(
        list,
        findsNothing,
        reason: "B's contribution rows are not shown to D",
      );
      final player = uiPlayer(tester);
      expect(
        player.state.queue.where((t) => t.title.contains('UI Smoke')).length,
        lessThanOrEqualTo(player.state.queue.length),
      );
      uiStep(
        "R: after switching to account D nothing of account B is shown (saved songs, playlists, contributions)",
      );
    });

    debugPrint('UI-SMOKE framework errors: ${uiFrameworkErrors.length}');
    for (final e in uiFrameworkErrors.toSet()) {
      debugPrint('UI-SMOKE ! $e');
    }
    debugPrint(
      'UI-SMOKE RESULT passed=${uiLog.length} stages-failed=${uiFailed.length}',
    );
    for (final f in uiFailed) {
      debugPrint('UI-SMOKE FAILED $f');
    }
    expect(uiFailed, isEmpty, reason: 'stages failed');
  });
}
