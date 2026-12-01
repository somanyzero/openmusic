import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/services/playback/shared_playback_launcher.dart';
import 'package:owlsonic/core/utils/locale_keys_v2.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';

/// How long a Play the user pressed waits for the lookup of the verified
/// stream. Longer than the 700 ms start budget of an automatic start: nothing
/// else will play if the answer is missed.
const explicitPlayPatience = Duration(seconds: 6);

enum SharedPlayResult { started, notAvailable, featureOff }

int _sharedPlayRequestGeneration = 0;

/// Plays a song from its verified OwlSonic stream without saving it: asks the
/// launcher (one resolve, short budget) and, if a stream exists, puts the item
/// in the ONE player queue. Nothing is stored in the Library.
Future<SharedPlayResult> playSharedPlayable(
  BuildContext context,
  SharedPlayable playable, {
  SharedPlaybackLauncher? launcher,
  Duration? resumePosition,
}) async {
  final generation = ++_sharedPlayRequestGeneration;
  final player = context.read<PlayerBloc>();
  final launch = await (launcher ?? getIt<SharedPlaybackLauncher>()).prepare(
    playable,
    within: explicitPlayPatience,
  );
  if (generation != _sharedPlayRequestGeneration) {
    return SharedPlayResult.started;
  }
  switch (launch) {
    case SharedReady(:final track):
      player.add(PlayerQueueSet([track], startTrack: track));
      if (resumePosition != null && resumePosition > Duration.zero) {
        player.add(PlayerSeeked(resumePosition));
      }
      return SharedPlayResult.started;
    case SharedUnavailable(:final reason):
      return reason == SharedUnavailableReason.featureOff
          ? SharedPlayResult.featureOff
          : SharedPlayResult.notAvailable;
  }
}

/// Tells the user why a Play did not start; silent when it started.
void showSharedPlayResult(BuildContext context, SharedPlayResult result) {
  final key = switch (result) {
    SharedPlayResult.started => null,
    SharedPlayResult.notAvailable => LocaleKeysV2.homePlayNotFound,
    SharedPlayResult.featureOff => LocaleKeysV2.homePlayFeatureOff,
  };
  if (key == null || !context.mounted) return;
  ScaffoldMessenger.of(
    context,
  ).showSnackBar(SnackBar(content: Text(context.tr(key))));
}
