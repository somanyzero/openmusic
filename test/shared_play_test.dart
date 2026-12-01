import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/playback/shared_playback_launcher.dart';
import 'package:owlsonic/layers/domain/entities/playable_ref.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/shared/playback/shared_play.dart';

import 'support/ux_harness.dart';

class _Launcher implements SharedPlaybackLauncher {
  _Launcher(this.answer);
  SharedLaunch Function(SharedPlayable) answer;
  final prepared = <SharedPlayable>[];

  @override
  Future<SharedLaunch> prepare(
    SharedPlayable playable, {
    Duration? within,
  }) async {
    prepared.add(playable);
    return answer(playable);
  }

  @override
  void prefetch(Iterable<SharedPlayable> playables) {}
  @override
  Duration get startBudget => Duration.zero;
}

void main() {
  useTestLocalization();
  const asset = SharedPlayable.asset(assetId: 'asset-1', title: 'Shared Song');

  Future<SharedPlayResult> run(
    WidgetTester tester,
    _Launcher launcher,
    RecordingPlayerBloc player,
  ) async {
    late SharedPlayResult result;
    await pumpApp(
      tester,
      providers: [BlocProvider<PlayerBloc>.value(value: player)],
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              result = await playSharedPlayable(
                context,
                asset,
                launcher: launcher,
              );
              if (context.mounted) showSharedPlayResult(context, result);
            },
            child: const Text('go'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    return result;
  }

  testWidgets('a verified shared asset is queued in the one player, unsaved', (
    tester,
  ) async {
    final player = RecordingPlayerBloc();
    final launcher = _Launcher((p) => SharedReady(p.toTrack()));
    final result = await run(tester, launcher, player);

    expect(result, SharedPlayResult.started);
    final queued = player.events.single as PlayerQueueSet;
    expect(queued.tracks.single.id, const SharedAssetRef('asset-1').storageKey);
    expect(
      queued.tracks.single.filePath,
      isNull,
      reason: 'no file, no Track row',
    );
    expect(queued.autoPlay, isTrue);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('no verified stream: nothing is queued and the user is told', (
    tester,
  ) async {
    final player = RecordingPlayerBloc();
    final launcher = _Launcher(
      (_) => const SharedUnavailable(SharedUnavailableReason.notAvailable),
    );
    final result = await run(tester, launcher, player);
    expect(result, SharedPlayResult.notAvailable);
    expect(player.events, isEmpty);
    expect(find.text('This track is no longer available'), findsOneWidget);
  });

  testWidgets('feature off is reported as such', (tester) async {
    final player = RecordingPlayerBloc();
    final launcher = _Launcher(
      (_) => const SharedUnavailable(SharedUnavailableReason.featureOff),
    );
    final result = await run(tester, launcher, player);
    expect(result, SharedPlayResult.featureOff);
    expect(player.events, isEmpty);
    expect(find.text('OwlSonic Streaming is not available'), findsOneWidget);
  });
}
