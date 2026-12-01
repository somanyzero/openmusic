import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/recommendation/wave_feedback_store.dart';
import 'package:owlsonic/core/services/recommendation/wave_mix.dart';
import 'package:owlsonic/core/services/recommendation/wave_mix_settings.dart';
import 'package:owlsonic/layers/domain/entities/mood_wave.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/entities/wave_session.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/features/wave/ui/wave_mix_panel.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

import 'support/ux_harness.dart';

void main() {
  useTestLocalization();
  late WaveMixSettings settings;
  late AccountScope scope;
  late WaveFeedbackStore feedback;

  setUp(() {
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
    settings = WaveMixSettings(preferences: SharedPreferencesAsync());
    scope = AccountScope()..change('acc-a');
    feedback = WaveFeedbackStore(
      scope: scope,
      preferences: SharedPreferencesAsync(),
    );
  });
  tearDown(() => SharedPreferencesAsyncPlatform.instance = null);

  WaveSession session() => WaveSession.startMood(
    targetValence: .2,
    targetArousal: 0,
    radius: .3,
    mode: MoodWaveMode.stay,
  );

  PlayerState playing() => PlayerState(
    queue: [
      localTrack('lib-1', 'Library Song'),
      const SharedPlayable.asset(
        assetId: 'a-1',
        title: 'New Song One',
      ).toTrack(),
      const SharedPlayable.asset(
        assetId: 'a-2',
        title: 'New Song Two',
      ).toTrack(),
      localTrack('lib-2', 'Second Library Song'),
    ],
    queueItemIds: const ['s0', 's1', 's2', 's3'],
    waveSession: session(),
  );

  Future<RecordingPlayerBloc> pump(
    WidgetTester tester, {
    PlayerState? state,
    Locale locale = const Locale('en'),
  }) async {
    final bloc = RecordingPlayerBloc(state);
    await pumpApp(
      tester,
      theme: ThemeData(),
      locale: locale,
      providers: [BlocProvider<PlayerBloc>.value(value: bloc)],
      home: Scaffold(
        body: SingleChildScrollView(
          child: WaveMixView(
            settings: settings.mode,
            onMode: settings.set,
            feedback: feedback,
          ),
        ),
      ),
    );
    return bloc;
  }

  testWidgets('three modes, BALANCED by default; choosing one is remembered', (
    tester,
  ) async {
    await pump(tester);
    expect(find.text('My Library'), findsOneWidget);
    expect(find.text('Balanced'), findsOneWidget);
    expect(find.text('Discover'), findsOneWidget);
    expect(find.textContaining('About half your songs'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('wave-mode-discover')));
    await tester.pump();
    expect(settings.mode.value, WaveMixMode.discover);
    expect(find.text('Only songs new to you.'), findsOneWidget);

    // A new settings object (an app restart) reads the saved choice.
    final restarted = WaveMixSettings(preferences: SharedPreferencesAsync());
    await tester.runAsync(restarted.load);
    expect(restarted.mode.value, WaveMixMode.discover);

    await tester.tap(find.byKey(const ValueKey('wave-mode-myLibrary')));
    await tester.pump();
    expect(find.text('Only songs you saved.'), findsOneWidget);
    expect(find.byKey(const ValueKey('wave-session-panel')), findsNothing);
  });

  testWidgets(
    'while a Wave plays the session panel shows origin labels without deferred-mode notice',
    (tester) async {
      await pump(tester, state: playing());
      expect(
        find.byKey(const ValueKey('wave-mode-applies-next')),
        findsNothing,
      );
      expect(find.text('Library Song'), findsOneWidget);
      expect(find.text('From your Library'), findsWidgets);
      expect(find.text('New to you · not saved'), findsWidgets);
    },
  );

  testWidgets(
    'a new, unsaved song is labelled and can seed More like this (server side)',
    (tester) async {
      final state = PlayerState(
        queue: [
          const SharedPlayable.asset(
            assetId: 'a-1',
            title: 'New Song One',
          ).toTrack(),
        ],
        queueItemIds: const ['s0'],
        waveSession: session(),
      );
      await pump(tester, state: state);
      expect(find.text('New Song One'), findsOneWidget);
      expect(
        tester
            .widget<TextButton>(
              find.byKey(const ValueKey('wave-more-like-this')),
            )
            .onPressed,
        isNotNull,
      );
      expect(find.byKey(const ValueKey('wave-save-unavailable')), findsNothing);
    },
  );

  testWidgets('More like this on a Library song starts a track Wave', (
    tester,
  ) async {
    final bloc = await pump(tester, state: playing());
    await tester.tap(find.byKey(const ValueKey('wave-more-like-this')));
    final event = bloc.events.single as PlayerTrackWaveStarted;
    expect(event.track.id, 'lib-1');
  });

  testWidgets(
    "Don't recommend blocks the song, removes it from the queue, and can be undone",
    (tester) async {
      final bloc = await pump(tester, state: playing());
      await tester.tap(
        find.byKey(const ValueKey('wave-block-${'shared:a-2'}')),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();

      expect(feedback.isBlocked('shared:a-2'), isTrue);
      final removed = bloc.events.whereType<PlayerQueueItemRemoved>().single;
      expect(removed.queueItemId, 's2');
      expect(
        find.text("Won't be recommended again on this device"),
        findsOneWidget,
      );

      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.text('Undo'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      expect(feedback.isBlocked('shared:a-2'), isFalse);
    },
  );

  testWidgets(
    "Don't recommend on the current song removes its slot atomically without double-skipping",
    (tester) async {
      final bloc = await pump(tester, state: playing());
      await tester.tap(find.byKey(const ValueKey('wave-dont-recommend')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      expect(bloc.events.map((e) => e.runtimeType), [PlayerQueueItemRemoved]);
      expect((bloc.events.single as PlayerQueueItemRemoved).queueItemId, 's0');
      expect(feedback.isBlocked('lib-1'), isTrue);
    },
  );

  testWidgets('Play next moves an upcoming song right after the current one', (
    tester,
  ) async {
    final bloc = await pump(tester, state: playing());
    // 'New Song One' is already next: no move. 'New Song Two' is at index 2.
    expect(
      find.byKey(const ValueKey('wave-play-next-shared:a-1')),
      findsNothing,
    );
    await tester.tap(find.byKey(const ValueKey('wave-play-next-shared:a-2')));
    final move = bloc.events.single as PlayerQueueItemMoved;
    expect((move.from, move.to), (2, 1));
  });

  testWidgets('Russian', (tester) async {
    await pump(tester, state: playing(), locale: const Locale('ru'));
    expect(find.text('Моя медиатека'), findsOneWidget);
    expect(find.text('Баланс'), findsOneWidget);
    expect(find.text('Открытия'), findsOneWidget);
    expect(find.textContaining('Новое для вас'), findsWidgets);
  });

  test(
    'feedback is isolated per account and device-scoped when signed out',
    () async {
      await feedback.block('shared:x');
      expect(feedback.isBlocked('shared:x'), isTrue);

      scope.change('acc-b');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        feedback.blocked.value,
        isEmpty,
        reason: 'another account sees none',
      );
      await feedback.block('shared:y');

      scope.change('acc-a');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(feedback.blocked.value, {'shared:x'});

      scope.change(null);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(feedback.blocked.value, isEmpty);
      await feedback.block('local-z');
      expect(feedback.blocked.value, {
        'local-z',
      }, reason: 'signed-out blocks persist in isolated device scope');

      scope.change('acc-a');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(feedback.blocked.value, {'shared:x'});
    },
  );

  test('ValueListenable type of the mode', () {
    expect(settings.mode, isA<ValueListenable<WaveMixMode>>());
  });
}
