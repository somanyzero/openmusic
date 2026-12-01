import 'dart:async';
import 'dart:io';

import 'package:owlsonic/core/network/owlsonic/auth_session.dart';
import 'package:owlsonic/core/services/cloud/external_play_reporter.dart';
import 'package:owlsonic/core/services/cloud/playback_progress_reporter.dart';
import 'package:owlsonic/core/services/playback/playback_controller.dart';
import 'package:owlsonic/core/services/recommendation/wave_feedback_store.dart';
import 'package:flutter/material.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/services/recommendation/unsaved_wave_source.dart';
import 'package:owlsonic/core/services/recommendation/wave_mix_settings.dart';
import 'package:owlsonic/core/services/recommendation/wave_recommendation_engine.dart';
import 'package:owlsonic/layers/data/repositories/cloud_local_store.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/services/wave_scope.dart';
import 'package:owlsonic/layers/domain/entities/statistic.dart';
import 'package:owlsonic/layers/domain/repositories/artist_repository.dart';
import 'package:owlsonic/layers/domain/repositories/download_task_repository.dart';
import 'package:owlsonic/layers/domain/repositories/listening_summary_repository.dart';
import 'package:owlsonic/layers/domain/repositories/playlist_repository.dart';
import 'package:owlsonic/layers/domain/repositories/search_source.dart';
import 'package:owlsonic/layers/domain/repositories/track_preference_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_external_actions.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';
import 'package:owlsonic/layers/domain/usecases/build_playback_queue_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/skip_track_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/clear_history_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/create_playlist_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/fetch_track_preview_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/get_history_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/get_statistic_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/remove_track_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/retry_track_download_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/save_listening_summary_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/update_track_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/watch_artist_summaries_use_case.dart';
import 'package:owlsonic/layers/presentation/features/onboarding/bloc/onboarding_cubit.dart';
import 'package:owlsonic/layers/presentation/features/artist/bloc/artists/artists_cubit.dart';
import 'package:owlsonic/layers/presentation/shared/blocs/download_status/download_status_cubit.dart';
import 'package:owlsonic/layers/presentation/shared/blocs/music_analysis_status/music_analysis_status_cubit.dart';
import 'package:owlsonic/layers/presentation/features/history/bloc/history/history_bloc.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/features/playlist/bloc/playlist/playlist_bloc.dart';
import 'package:owlsonic/layers/presentation/features/statistic/bloc/statistic/statistic_bloc.dart';
import 'package:owlsonic/core/services/track_source_resolver.dart';
import 'package:owlsonic/layers/domain/usecases/add_track_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/get_tracks_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/search_use_case.dart';
import 'package:owlsonic/layers/presentation/features/account/bloc/cloud_session_cubit.dart';
import 'package:owlsonic/layers/presentation/features/cloud_status/cloud_status_cubit.dart';
import 'package:owlsonic/layers/presentation/features/wave/bloc/wave_readiness_cubit.dart';
import 'package:owlsonic/layers/presentation/features/track/bloc/add_track/add_track_bloc.dart';
import 'package:owlsonic/layers/presentation/features/search/bloc/search/search_bloc.dart';
import 'package:owlsonic/layers/presentation/features/track/bloc/track/track_bloc.dart';
import 'package:path/path.dart' as p;

class BlocScope extends StatelessWidget {
  final Widget child;

  const BlocScope({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    return MultiBlocProvider(
      providers: [
        BlocProvider(
          create: (context) => ArtistsCubit(
            WatchArtistSummariesUseCase(getIt<ArtistRepository>()),
          ),
        ),
        BlocProvider<TrackBloc>(
          create: (context) => TrackBloc(
            trackChangesStream: getIt<TrackRepository>().watchChanges(),
            getTracksUseCase: GetTracksUseCase(getIt<TrackRepository>()),
            addTrackUseCase: getIt<AddTrackUseCase>(),
            removeTrackUseCase: RemoveTrackUseCase(
              trackRemovalRepository: getIt(),
            ),
            updateTrackUseCase: UpdateTrackUseCase(
              trackRepository: getIt<TrackRepository>(),
            ),
            searchUseCase: SearchUseCase(
              trackRepository: getIt<TrackRepository>(),
              searchSource: getIt<SearchSource>(),
            ),
            preferenceRepository: getIt<TrackPreferenceRepository>(),
          ),
        ),

        BlocProvider(
          create: (context) => AddTrackBloc(
            addTrackUseCase: getIt<AddTrackUseCase>(),
            fetchTrackPreviewUseCase: FetchTrackPreviewUseCase(
              trackResolver: getIt<TrackSourceResolver>(),
            ),
          ),
        ),
        BlocProvider(
          create: (context) => PlaylistBloc(
            createPlaylistUseCase: CreatePlaylistUseCase(
              getIt<PlaylistRepository>(),
            ),
            playlistChangesStream: getIt<PlaylistRepository>()
                .watchPlaylistSummaries(),
          ),
        ),
        BlocProvider(
          create: (context) => PlayerBloc(
            service: getIt<AudioPlayerPort>(),
            saveListeningSummary: SaveListeningSummaryUseCase(
              repo: getIt<ListeningSummaryRepository>(),
            ),
            checkpoints: getIt(),
            buildQueue: BuildPlaybackQueueUseCase(),
            restorePlayback: getIt(),
            sessions: getIt(),
            skipTrack: const SkipTrackUseCase(),
            commands: getIt(),
            listeningTracker: getIt(),
            analytics: getIt(),
            waveRecommendationEngine: getIt<WaveRecommendationEngine>(),
            // The unsaved half of a Wave is mixed in by the orchestrator,
            // before the queue is built.
            unsavedWaveSource: getIt<UnsavedWaveSource>(),
            waveMixModeListenable: getIt<WaveMixSettings>().mode,
            waveBlockedIds: () => getIt<WaveFeedbackStore>().blocked.value,
            waveScope: getIt<WaveScope>(),
            accountScope: getIt<AccountScope>(),
            signedInChanges: getIt<AuthSession>().changes
                .map((s) => s == AuthStatus.signedIn)
                .distinct(),
            rekeyedTracks: getIt<CloudLocalStore>().rekeyedTracks,
            deletedTrackIds: getIt<CloudLocalStore>().purgedOrDeletedTrackIds,
            hasLocalUserFile: (track) {
              final path = track.filePath;
              if (path == null || path.isEmpty) return false;
              if (!p.isAbsolute(path) && !getIt.isRegistered<String>()) {
                return false;
              }
              final resolved = p.isAbsolute(path)
                  ? path
                  : p.join(getIt<String>(), path);
              return File(resolved).existsSync();
            },
            canPlayTrack: getIt<PlaybackController>().canPlay,
            onReportProgress:
                (track, position, duration, {required completed}) {
                  if (!getIt.isRegistered<PlaybackProgressReporter>()) return;
                  final reporter = getIt<PlaybackProgressReporter>();
                  if (!track.isSharedPlayable) {
                    final ref = TrackItemRef(track.id);
                    if (completed) {
                      unawaited(
                        reporter.onPause(
                          ref,
                          position: position,
                          duration: duration,
                        ),
                      );
                    } else {
                      unawaited(
                        reporter.onPosition(
                          ref,
                          position: position,
                          duration: duration,
                        ),
                      );
                    }
                    return;
                  }
                  final providerPair = switch ((
                    track.providerItemRef,
                    track.directProviderItemRef,
                  )) {
                    (final ref?, _) => (ref.provider, ref.providerTrackId),
                    (_, final ref?) => (ref.provider, ref.providerTrackId),
                    _ => null,
                  };
                  if (providerPair == null) return;
                  unawaited(() async {
                    try {
                      if (!getIt.isRegistered<CloudLocalStore>()) return;
                      final externalId = await getIt<CloudLocalStore>()
                          .findExternalItemId(providerPair.$1, providerPair.$2);
                      if (externalId == null) return;
                      final ref = ExternalLibraryRef(externalId);
                      if (completed) {
                        await reporter.onPause(
                          ref,
                          position: position,
                          duration: duration,
                        );
                      } else {
                        await reporter.onPosition(
                          ref,
                          position: position,
                          duration: duration,
                        );
                      }
                    } catch (_) {}
                  }());
                },
            onExternalPlayCompleted: (track, listened) {
              final providerPair = switch ((
                track.providerItemRef,
                track.directProviderItemRef,
              )) {
                (final ref?, _) => (ref.provider, ref.providerTrackId),
                (_, final ref?) => (ref.provider, ref.providerTrackId),
                _ => null,
              };
              if (providerPair == null) return;
              unawaited(() async {
                try {
                  if (!getIt.isRegistered<CloudLocalStore>() ||
                      !getIt.isRegistered<ExternalPlayReporter>()) {
                    return;
                  }
                  final externalId = await getIt<CloudLocalStore>()
                      .findExternalItemId(providerPair.$1, providerPair.$2);
                  if (externalId == null) return;
                  await getIt<ExternalPlayReporter>().record(
                    externalId,
                    listenedMs: listened.inMilliseconds,
                  );
                } catch (_) {}
              }());
            },
          ),
        ),
        BlocProvider(
          create: (context) => StatisticBloc(
            getStatistics: GetStatisticsUseCase(
              repo: getIt<ListeningSummaryRepository>(),
            ),
            statisticChangesStream: getIt<ListeningSummaryRepository>()
                .watchChanges(),
          )..add(const LoadStatisticEvent(StatsPeriod.twoWeeks)),
        ),
        BlocProvider(
          create: (context) => SearchBloc(
            searchUseCase: SearchUseCase(
              trackRepository: getIt<TrackRepository>(),
              searchSource: getIt<SearchSource>(),
            ),
          ),
        ),
        BlocProvider(
          create: (context) => DownloadStatusCubit(
            tasks: getIt<DownloadTaskRepository>().watchAll(),
            retryDownload: RetryTrackDownloadUseCase(
              getIt<DownloadTaskRepository>(),
            ),
          ),
        ),

        BlocProvider(
          create: (context) => getIt<MusicAnalysisStatusCubit>()..initialize(),
        ),
        BlocProvider(
          create: (context) => HistoryBloc(
            getHistoryUseCase: GetHistoryUseCase(
              listeningSummaryRepository: getIt<ListeningSummaryRepository>(),
              trackRepository: getIt<TrackRepository>(),
            ),
            clearHistoryUseCase: ClearHistoryUseCase(
              listeningSummaryRepository: getIt<ListeningSummaryRepository>(),
            ),
            historyChanges: getIt<ListeningSummaryRepository>().watchChanges(),
          )..add(const LoadHistoryEvent()),
        ),
        BlocProvider(create: (context) => getIt<CloudSessionCubit>()),
        BlocProvider(create: (context) => getIt<CloudStatusCubit>()),
        BlocProvider(
          create: (context) => getIt<WaveReadinessCubit>()..initialize(),
        ),
        BlocProvider(
          create: (context) => getIt<OnboardingCubit>()..initialize(),
        ),
      ],
      child: RepositoryProvider<TrackExternalActions>.value(
        value: getIt<TrackExternalActions>(),
        child: child,
      ),
    );
  }
}
