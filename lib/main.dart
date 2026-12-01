import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:audio_service/audio_service.dart';
import 'package:easy_localization/easy_localization.dart' hide TextDirection;
import 'package:flutter/foundation.dart' show kDebugMode, kReleaseMode;
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:owlsonic/core/app_router/app_router.dart';
import 'package:owlsonic/core/bootstrap/app_initializer.dart';
import 'package:owlsonic/core/bootstrap/app_lifecycle_scope.dart';
import 'package:owlsonic/core/bootstrap/bootstrap_host.dart';
import 'package:owlsonic/core/config/owlsonic_api_config.dart';
import 'package:owlsonic/core/di/bloc_scope.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/native/owlsonic_native_bridge.dart';
import 'package:owlsonic/core/network/owlsonic/auth_session.dart';
import 'package:owlsonic/core/services/audio_player/owlsonic_audio_handler.dart';
import 'package:owlsonic/core/services/cloud/auto_sync_settings.dart';
import 'package:owlsonic/core/services/cloud/device_storage_mode_store.dart';
import 'package:owlsonic/core/services/playback/playback_controller.dart';
import 'package:owlsonic/core/services/workspace/account_workspace_controller.dart';
import 'package:owlsonic/core/telemetry/app_diagnostics_log.dart';
import 'package:owlsonic/core/telemetry/posthog_analytics_tracker.dart';
import 'package:owlsonic/core/telemetry/sentry_crash_reporter.dart';
import 'package:owlsonic/core/telemetry/telemetry_consent_store.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/core/utils/app_bloc_observer.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/domain/repositories/playback_command_bus.dart';
import 'package:owlsonic/layers/presentation/features/onboarding/bloc/onboarding_cubit.dart';
import 'package:owlsonic/layers/presentation/features/onboarding/ui/welcome_screen.dart';
import 'package:owlsonic/layers/presentation/features/startup/ui/startup_screen.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final isDesktop = Platform.isMacOS || Platform.isWindows || Platform.isLinux;
  PaintingBinding.instance.imageCache
    ..maximumSize = isDesktop ? 250 : 150
    ..maximumSizeBytes = (isDesktop ? 48 : 32) * 1024 * 1024;
  OwlsonicNativeBridge.ensureInitialized();
  if (Platform.isWindows || Platform.isLinux) {
    JustAudioMediaKit.ensureInitialized();
  }

  ErrorWidget.builder = (FlutterErrorDetails details) => Directionality(
    textDirection: TextDirection.ltr,
    child: ColoredBox(
      color: AppColors.bg,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.error_outline_rounded,
                  color: AppColors.error,
                  size: 36,
                ),
                const SizedBox(height: 12),
                Text(
                  'Something went wrong while rendering this view.',
                  textAlign: TextAlign.center,
                  style: AppText.bodyM.copyWith(color: AppColors.text),
                ),
                if (kDebugMode) ...[
                  const SizedBox(height: 8),
                  Text(
                    details.exceptionAsString(),
                    textAlign: TextAlign.center,
                    maxLines: 6,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.bodyXS.copyWith(color: AppColors.textSub),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    ),
  );

  void writeLastErrorLog(String source, Object error, StackTrace? stack) {
    unawaited(() async {
      try {
        final dir = await getApplicationSupportDirectory();
        final file = File('${dir.path}${Platform.pathSeparator}last_flutter_error.log');
        final stamp = DateTime.now().toUtc().toIso8601String();
        await file.writeAsString(
          '[$stamp] $source\n$error\n${stack ?? StackTrace.current}\n',
          flush: true,
        );
      } catch (_) {}
    }());
  }

  FlutterError.onError = (details) {
    if (kDebugMode) {
      FlutterError.presentError(details);
    }
    if (!details.silent) {
      writeLastErrorLog('flutter.framework', details.exception, details.stack);
      unawaited(
        AppLogger.captureException(
          details.exception,
          details.stack ?? StackTrace.current,
          operation: 'flutter.framework',
        ),
      );
    }
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    writeLastErrorLog('flutter.platform_dispatcher', error, stack);
    unawaited(
      AppLogger.captureException(
        error,
        stack,
        operation: 'flutter.platform_dispatcher',
        fatal: true,
      ),
    );
    return true;
  };
  Bloc.observer = const AppBlocObserver();

  final consentStore = SharedPreferencesTelemetryConsentStore();
  final crashReporter = SentryCrashReporter();
  String? appVersion;
  String? buildNumber;
  try {
    final info = await PackageInfo.fromPlatform();
    appVersion = info.version;
    buildNumber = info.buildNumber;
  } catch (_) {}
  final analyticsTracker = PostHogAnalyticsTracker(
    appVersion: appVersion,
    buildNumber: buildNumber,
  );
  var consentEnabled = false;
  var analyticsEnabled = false;
  AppLogger.configure(crashReporter);

  String? appDir;
  AccountWorkspaceController? workspaceController;
  StreamSubscription<AuthStatus>? authChangesSub;
  var audioInitialized = false;
  var firstFrameRan = false;

  final initializer = AppInitializer([
    BootstrapStep(BootstrapPhase.telemetryConsent, () async {
      await AppDiagnosticsLog.instance.initialize();
      try {
        consentEnabled = await consentStore.load();
        analyticsEnabled = await consentStore.loadAnalytics();
      } catch (error, stackTrace) {
        await AppLogger.captureException(
          error,
          stackTrace,
          operation: 'telemetry.load_consent',
        );
      }
    }),
    const BootstrapStep(
      BootstrapPhase.localization,
      EasyLocalization.ensureInitialized,
    ),
    BootstrapStep(BootstrapPhase.appDirectory, () async {
      appDir = (await getApplicationDocumentsDirectory()).path;
    }),
    BootstrapStep(BootstrapPhase.dependencies, () async {
      OwlSonicApiConfig.fromEnvironment().ensureReleaseReady(
        releaseMode: kReleaseMode,
      );
      await authChangesSub?.cancel();
      authChangesSub = null;
      if (getIt.isRegistered<String>()) await getIt.reset();
      workspaceController = await configureAppWithAccountWorkspaces(
        appDir: appDir!,
        crashReporter: crashReporter,
        analyticsTracker: analyticsTracker,
        telemetryConsentStore: consentStore,
        initialTelemetryConsent: consentEnabled,
        initialAnalyticsConsent: analyticsEnabled,
      );
      var lastEpoch = getIt<AuthSession>().epoch;
      authChangesSub = getIt<AuthSession>().changes.listen((_) {
        final epoch = getIt<AuthSession>().epoch;
        if (epoch != lastEpoch) {
          lastEpoch = epoch;
          unawaited(analyticsTracker.resetIdentity());
        }
      });
      await getIt<DeviceStorageModeStore>().load();
      await getIt<AutoSyncSettings>().load();
    }),
    BootstrapStep(BootstrapPhase.recovery, () async {
      // Workspace bootstrap lifecycle observer is started inside
      // AccountWorkspaceController.initialize().
    }),
    BootstrapStep(BootstrapPhase.audio, () async {
      if (audioInitialized) return;
      await AudioService.init(
        builder: () => OwlsonicAudioHandler(
          playback: getIt<PlaybackController>(),
          commands: getIt<PlaybackCommandBus>(),
        ),
        config: const AudioServiceConfig(
          androidNotificationChannelId: 'com.somany.owlsonic.audio',
          androidNotificationChannelName: 'Audio playback',
          androidNotificationOngoing: true,
        ),
      );
      audioInitialized = true;
    }),
  ]);

  runApp(
    BootstrapHost(
      initializer: initializer,
      appBuilder: (_) => MainApp(
        onFirstFrame: () async {
          if (firstFrameRan) return;
          firstFrameRan = true;
          if (workspaceController != null) {
            unawaited(workspaceController!.startDeferredWorkers());
          }
          final stopwatch = Stopwatch()..start();
          if (consentEnabled) unawaited(crashReporter.setEnabled(true));
          if (analyticsEnabled) unawaited(analyticsTracker.setEnabled(true));
          stopwatch.stop();
          await AppLogger.info(
            'Deferred telemetry: ${stopwatch.elapsedMilliseconds} ms',
            operation: 'startup.deferred.telemetry',
          );
        },
      ),
    ),
  );
}

class MainApp extends StatelessWidget {
  const MainApp({super.key, this.onFirstFrame});

  final Future<void> Function()? onFirstFrame;

  @override
  Widget build(BuildContext context) {
    final workspaceController =
        getIt.isRegistered<AccountWorkspaceController>()
        ? getIt<AccountWorkspaceController>()
        : null;

    if (workspaceController == null) {
      return BlocScope(
        child: AppLifecycleScope(
          onFirstFrame: onFirstFrame,
          child: MaterialApp.router(
            theme: AppTheme.dark,
            debugShowCheckedModeBanner: false,
            routerConfig: AppRouter.router,
            localizationsDelegates: context.localizationDelegates,
            supportedLocales: context.supportedLocales,
            locale: context.locale,
            builder: (context, child) => _StartupGate(child: child),
          ),
        ),
      );
    }

    return ValueListenableBuilder<AccountWorkspaceState>(
      valueListenable: workspaceController.state,
      builder: (context, ws, _) {
        if (ws.isSwitching) {
          return const Directionality(
            key: ValueKey('workspace-switching-screen'),
            textDirection: TextDirection.ltr,
            child: ColoredBox(
              color: AppColors.bg,
              child: Center(
                child: SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: AppColors.accent,
                  ),
                ),
              ),
            ),
          );
        }
        return BlocScope(
          key: ValueKey('workspace-bloc-scope-${ws.generation}'),
          child: AppLifecycleScope(
            key: ValueKey('workspace-lifecycle-${ws.generation}'),
            onFirstFrame: onFirstFrame,
            child: MaterialApp.router(
              key: ValueKey('workspace-router-app-${ws.generation}'),
              theme: AppTheme.dark,
              debugShowCheckedModeBanner: false,
              routerConfig: AppRouter.router,
              localizationsDelegates: context.localizationDelegates,
              supportedLocales: context.supportedLocales,
              locale: context.locale,
              builder: (context, child) => _StartupGate(child: child),
            ),
          ),
        );
      },
    );
  }
}

class _StartupGate extends StatelessWidget {
  const _StartupGate({required this.child});

  final Widget? child;

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<OnboardingCubit, OnboardingState>(
      builder: (context, onboardingState) {
        if (!onboardingState.isReady) return const StartupScreen();
        if (!onboardingState.isCompleted) return const WelcomeScreen();
        return child ?? const SizedBox.shrink();
      },
    );
  }
}
