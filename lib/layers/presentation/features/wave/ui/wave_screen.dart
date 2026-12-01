import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:owlsonic/core/app_router/app_router_names.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/layout/app_layout.dart';
import 'package:owlsonic/core/services/cloud/server_capabilities_service.dart';
import 'package:owlsonic/core/services/recommendation/wave_mix.dart';
import 'package:owlsonic/core/services/recommendation/wave_mix_settings.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/presentation/features/cloud_status/cloud_status_cubit.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/features/player/ui/widgets/wave_card.dart';
import 'package:owlsonic/layers/presentation/features/wave/ui/wave_mix_panel.dart';
import 'package:owlsonic/layers/presentation/features/track/bloc/track/track_bloc.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/desktop_state_view.dart';

/// Wave as a destination: start it in one tap, pick a mood, or customize.
/// Desktop reaches it from the sidebar; on mobile Home carries the same card.
class WaveScreen extends StatelessWidget {
  const WaveScreen({super.key});

  static final _fallbackMix = ValueNotifier<WaveMixMode>(WaveMixMode.myLibrary);
  static final _fallbackCaps = ValueNotifier<CapabilitiesState>(
    const CapabilitiesState.unknown(),
  );

  @override
  Widget build(BuildContext context) {
    final mixListenable = getIt.isRegistered<WaveMixSettings>()
        ? getIt<WaveMixSettings>().mode
        : _fallbackMix;
    final capsListenable = getIt.isRegistered<ServerCapabilitiesService>()
        ? getIt<ServerCapabilitiesService>().state
        : _fallbackCaps;
    final desktop = AppLayout.isDesktopPlatform;
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        backgroundColor: AppColors.bg,
        scrolledUnderElevation: 0,
        automaticallyImplyLeading: !desktop,
        title: Text(
          context.tr('waveSession.title'),
          style: desktop ? AppText.display2 : AppText.display3,
        ),
      ),
      body: ListenableBuilder(
        listenable: Listenable.merge([mixListenable, capsListenable]),
        builder: (context, _) => BlocBuilder<TrackBloc, TrackState>(
          builder: (context, state) {
            if (state is! TrackLoaded) {
              return const Center(child: CircularProgressIndicator());
            }
            final signedIn =
                context.watch<CloudStatusCubit?>()?.state.signedIn ?? false;
            final hasActiveWave = context.select<PlayerBloc, bool>(
              (b) => b.state.waveSession != null,
            );
            final discoverAvailable = canStartDiscoverWave(signedIn: signedIn);
            if (state.tracks.isEmpty && !discoverAvailable && !hasActiveWave) {
              return DesktopStateView(
                icon: Icons.waves_rounded,
                title: context.tr('wave.emptyTitle'),
                detail: context.tr('wave.emptyDescription'),
                actionLabel: context.tr('home.addMusic'),
                onAction: () => AppLayout.isDesktopPlatform
                    ? context.goNamed(AppRouterNames.importMusic)
                    : context.pushNamed(AppRouterNames.importMusic),
              );
            }
            return Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 680),
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
                  children: [
                    const WaveCard(padding: EdgeInsets.zero),
                    const WaveMixPanel(),
                    const SizedBox(height: 20),
                    Text(
                      context.tr('wave.howItWorks'),
                      key: const ValueKey('wave-how-it-works'),
                      style: AppText.bodyM,
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}
