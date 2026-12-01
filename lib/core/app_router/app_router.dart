import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:owlsonic/core/app_router/app_router_names.dart';
import 'package:owlsonic/core/app_router/transitions/fade_slide_transition_page.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/services/cloud/account_track_service.dart';
import 'package:owlsonic/core/services/playback/search_preview_launcher.dart';
import 'package:owlsonic/layers/domain/entities/artist_catalog_details.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/repositories/album_lookup_repository.dart';
import 'package:owlsonic/layers/domain/repositories/artist_catalog_repository.dart';
import 'package:owlsonic/layers/domain/repositories/owlsonic2_ports.dart';
import 'package:owlsonic/layers/domain/repositories/search_source.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:owlsonic/layers/presentation/features/album/bloc/album_cubit.dart';
import 'package:owlsonic/layers/presentation/features/album/ui/album_screen.dart';
import 'package:owlsonic/layers/presentation/features/artist_catalog/bloc/artist_catalog_cubit.dart';
import 'package:owlsonic/layers/presentation/features/artist_catalog/ui/artist_catalog_screen.dart';
import 'package:owlsonic/layers/presentation/features/artist/bloc/artist_detail/artist_detail_bloc.dart';
import 'package:owlsonic/layers/presentation/features/import_music/bloc/import_music/import_music_cubit.dart';
import 'package:owlsonic/layers/presentation/features/playlist/bloc/playlist_detail/playlist_detail_bloc.dart';
import 'package:owlsonic/layers/presentation/features/playlist/ui/all_playlists_screen.dart';
import 'package:owlsonic/layers/presentation/features/artist/ui/artist_screen.dart';
import 'package:owlsonic/layers/presentation/features/home/ui/home_screen.dart';
import 'package:owlsonic/layers/presentation/features/import_music/ui/import_music_screen.dart';
import 'package:owlsonic/layers/presentation/features/library/ui/library_screen.dart';
import 'package:owlsonic/layers/presentation/features/playlist/ui/playlist_screen.dart';
import 'package:owlsonic/layers/presentation/features/search/ui/search_screen.dart';
import 'package:owlsonic/layers/domain/entities/catalog/catalog_models.dart';
import 'package:owlsonic/layers/domain/repositories/catalog_repository.dart';
import 'package:owlsonic/layers/presentation/features/catalog/bloc/catalog_search_cubit.dart';
import 'package:owlsonic/layers/presentation/features/catalog/bloc/catalog_track_cubit.dart';
import 'package:owlsonic/layers/presentation/features/catalog/ui/catalog_search_screen.dart';
import 'package:owlsonic/layers/presentation/features/catalog/ui/catalog_track_screen.dart';
import 'package:owlsonic/layers/presentation/features/settings/ui/settings_screen.dart';
import 'package:owlsonic/layers/domain/entities/wave_session.dart';
import 'package:owlsonic/layers/presentation/features/mood_map/ui/mood_map_page.dart';
import 'package:owlsonic/layers/presentation/features/mood_map/bloc/mood_map/mood_map_cubit.dart';
import 'package:owlsonic/layers/presentation/features/history/ui/history_screen.dart';
import 'package:owlsonic/core/app_router/app_shell.dart';
import 'package:owlsonic/layers/presentation/features/telemetry/bloc/telemetry/telemetry_cubit.dart';
import 'package:owlsonic/layers/presentation/features/account/bloc/cloud_account_cubit.dart';
import 'package:owlsonic/layers/presentation/features/account/bloc/password_reset_cubit.dart';
import 'package:owlsonic/layers/presentation/features/account/bloc/verify_email_cubit.dart';
import 'package:owlsonic/layers/presentation/features/account/ui/cloud_account_screen.dart';
import 'package:owlsonic/layers/presentation/features/account/ui/forgot_password_screen.dart';
import 'package:owlsonic/layers/presentation/features/account/ui/verify_email_screen.dart';
import 'package:owlsonic/layers/presentation/features/wave/ui/wave_screen.dart';

class AppRouter {
  static GoRouter _router = _buildRouter();
  static GoRouter get router => _router;

  /// Creates a fresh [GoRouter] starting at Home for a newly mounted account
  /// workspace, avoiding stale Navigator GlobalKey reuse across rebuilds.
  static GoRouter reset() {
    final previous = _router;
    _router = _buildRouter();
    Future<void>.delayed(Duration.zero, () {
      try {
        previous.dispose();
      } catch (_) {}
    });
    return _router;
  }

  static GoRouter _buildRouter() => GoRouter(
    initialLocation: '/${AppRouterNames.home}',
    routes: [
      ShellRoute(
        builder: (context, state, child) => AppShell(child: child),
        routes: [
          // ── Top-level sidebar & mobile root tabs ──────────────────────────
          GoRoute(
            path: '/${AppRouterNames.home}',
            name: AppRouterNames.home,
            pageBuilder: (context, state) => DesktopTabTransitionPage<void>(
              key: state.pageKey,
              mobileInstant: true,
              child: const HomeScreen(),
            ),
          ),
          GoRoute(
            path: '/${AppRouterNames.library}',
            name: AppRouterNames.library,
            pageBuilder: (context, state) => DesktopTabTransitionPage<void>(
              key: state.pageKey,
              mobileInstant: true,
              child: const LibraryScreen(),
            ),
          ),
          GoRoute(
            path: '/${AppRouterNames.history}',
            name: AppRouterNames.history,
            pageBuilder: (context, state) => DesktopTabTransitionPage<void>(
              key: state.pageKey,
              mobileInstant: true,
              child: const HistoryScreen(),
            ),
          ),

          // ── Sidebar destinations & drill-down screens ─────────────────────
          GoRoute(
            path: '/${AppRouterNames.importMusic}',
            name: AppRouterNames.importMusic,
            pageBuilder: (context, state) => DesktopTabTransitionPage<void>(
              key: state.pageKey,
              child: BlocProvider(
                create: (_) => getIt<ImportMusicCubit>(),
                child: const ImportMusicScreen(),
              ),
            ),
          ),
          GoRoute(
            path: '/${AppRouterNames.playlist}/:id',
            name: AppRouterNames.playlist,
            pageBuilder: (context, state) {
              final playlistId = state.pathParameters['id'] ?? '';
              return FadeSlideTransitionPage<void>(
                key: ValueKey('playlist-$playlistId-${state.pageKey.value}'),
                child: BlocProvider(
                  key: ValueKey('playlist-bloc-$playlistId'),
                  create: (_) =>
                      getIt<PlaylistDetailBloc>()
                        ..add(PlaylistDetailLoad(playlistId)),
                  child: const PlaylistScreen(),
                ),
              );
            },
          ),
          GoRoute(
            path: '/${AppRouterNames.artist}/:id',
            name: AppRouterNames.artist,
            pageBuilder: (context, state) {
              final artistId = state.pathParameters['id'] ?? '';
              return FadeSlideTransitionPage<void>(
                key: ValueKey('artist-$artistId-${state.pageKey.value}'),
                child: BlocProvider(
                  key: ValueKey('artist-bloc-$artistId'),
                  create: (_) =>
                      getIt<ArtistDetailBloc>()
                        ..add(ArtistDetailLoad(artistId)),
                  child: const ArtistScreen(),
                ),
              );
            },
          ),
          GoRoute(
            path: '/${AppRouterNames.album}',
            name: AppRouterNames.album,
            pageBuilder: (context, state) {
              final extra = state.extra;
              final seedTrack = extra is Track ? extra : null;
              final albumSummary = extra is ArtistAlbumSummary ? extra : null;
              final keyTag = seedTrack?.id ?? albumSummary?.id ?? '_empty';
              return FadeSlideTransitionPage<void>(
                key: ValueKey('album-$keyTag-${state.pageKey.value}'),
                child: BlocProvider(
                  create: (_) => AlbumCubit(
                    lookup: getIt<AlbumLookupRepository>(),
                    seedTrack:
                        seedTrack ??
                        (albumSummary == null
                            ? Track(
                                id: '_empty',
                                title: '',
                                artists: const [],
                                duration: Duration.zero,
                                addedAt: DateTime.fromMillisecondsSinceEpoch(0),
                                source: const Source(
                                  type: SourceType.unknown,
                                  originalUrl: '',
                                ),
                              )
                            : null),
                    albumSummary: albumSummary,
                    previewLauncher: getIt.isRegistered<SearchPreviewLauncher>()
                        ? getIt<SearchPreviewLauncher>()
                        : null,
                    searchSource: getIt.isRegistered<SearchSource>()
                        ? getIt<SearchSource>()
                        : null,
                    externalLibrary: getIt.isRegistered<ExternalLibraryPort>()
                        ? getIt<ExternalLibraryPort>()
                        : null,
                    accountService: getIt.isRegistered<AccountTrackService>()
                        ? getIt<AccountTrackService>()
                        : null,
                    trackRepository: getIt.isRegistered<TrackRepository>()
                        ? getIt<TrackRepository>()
                        : null,
                  )..load(),
                  child: const AlbumScreen(),
                ),
              );
            },
          ),
          GoRoute(
            path: '/${AppRouterNames.artistCatalog}',
            name: AppRouterNames.artistCatalog,
            pageBuilder: (context, state) {
              final extra = state.extra;
              final queryArtist = state.uri.queryParameters['artist'];
              final args = extra is ArtistCatalogRouteArgs
                  ? extra
                  : (extra is Track
                        ? ArtistCatalogRouteArgs(
                            artistName: extra.artists
                                .map((a) => a.name)
                                .firstOrNull,
                            seedTrack: extra,
                          )
                        : (extra is String
                              ? ArtistCatalogRouteArgs(artistName: extra)
                              : ArtistCatalogRouteArgs(
                                  artistName: queryArtist,
                                )));
              final keyTag = args.seedTrack?.id ?? args.artistName ?? '_empty';
              return FadeSlideTransitionPage<void>(
                key: ValueKey('artist-cat-$keyTag-${state.pageKey.value}'),
                child: BlocProvider(
                  create: (_) => ArtistCatalogCubit(
                    lookup: getIt<ArtistCatalogRepository>(),
                    artistName: args.artistName,
                    seedTrack: args.seedTrack,
                    previewLauncher: getIt.isRegistered<SearchPreviewLauncher>()
                        ? getIt<SearchPreviewLauncher>()
                        : null,
                    searchSource: getIt.isRegistered<SearchSource>()
                        ? getIt<SearchSource>()
                        : null,
                    externalLibrary: getIt.isRegistered<ExternalLibraryPort>()
                        ? getIt<ExternalLibraryPort>()
                        : null,
                    accountService: getIt.isRegistered<AccountTrackService>()
                        ? getIt<AccountTrackService>()
                        : null,
                    trackRepository: getIt.isRegistered<TrackRepository>()
                        ? getIt<TrackRepository>()
                        : null,
                  )..load(),
                  child: const ArtistCatalogScreen(),
                ),
              );
            },
          ),
          GoRoute(
            path: '/${AppRouterNames.search}',
            name: AppRouterNames.search,
            pageBuilder: (context, state) => DesktopTabTransitionPage<void>(
              key: state.pageKey,
              child: const SearchScreen(),
            ),
          ),
          GoRoute(
            path: '/${AppRouterNames.catalog}',
            name: AppRouterNames.catalog,
            pageBuilder: (context, state) => FadeSlideTransitionPage<void>(
              key: state.pageKey,
              child: BlocProvider(
                create: (_) => getIt<CatalogSearchCubit>(),
                child: const CatalogSearchScreen(),
              ),
            ),
          ),
          // Sibling (not nested) so pushing it keeps the search page, and its
          // query, alive underneath.
          GoRoute(
            path: '/${AppRouterNames.catalogTrack}/:id',
            name: AppRouterNames.catalogTrack,
            pageBuilder: (context, state) {
              final extra = state.extra;
              return FadeSlideTransitionPage<void>(
                key: state.pageKey,
                child: BlocProvider(
                  create: (_) => CatalogTrackCubit(
                    repository: getIt<CatalogRepository>(),
                    id: state.pathParameters['id'] ?? '',
                    seed: extra is CatalogTrack ? extra : null,
                  )..load(),
                  child: const CatalogTrackScreen(),
                ),
              );
            },
          ),
          GoRoute(
            path: '/${AppRouterNames.allPlaylists}',
            name: AppRouterNames.allPlaylists,
            pageBuilder: (context, state) => DesktopTabTransitionPage<void>(
              key: state.pageKey,
              child: const AllPlaylistsScreen(),
            ),
          ),
          GoRoute(
            path: '/${AppRouterNames.settings}',
            name: AppRouterNames.settings,
            pageBuilder: (context, state) => DesktopTabTransitionPage<void>(
              key: state.pageKey,
              child: BlocProvider(
                create: (_) => getIt<TelemetryCubit>(),
                child: const SettingsScreen(),
              ),
            ),
          ),
          GoRoute(
            path: '/${AppRouterNames.about}',
            name: AppRouterNames.about,
            pageBuilder: (context, state) => FadeSlideTransitionPage<void>(
              key: state.pageKey,
              child: const AboutAppScreen(),
            ),
          ),
          GoRoute(
            path: '/${AppRouterNames.account}',
            name: AppRouterNames.account,
            pageBuilder: (context, state) => DesktopTabTransitionPage<void>(
              key: state.pageKey,
              child: BlocProvider(
                create: (_) => getIt<CloudAccountCubit>()..initialize(),
                child: CloudAccountScreen(
                  initialRegister:
                      state.uri.queryParameters['mode'] == 'register',
                ),
              ),
            ),
          ),
          GoRoute(
            path: '/${AppRouterNames.verifyEmail}',
            name: AppRouterNames.verifyEmail,
            pageBuilder: (context, state) => FadeSlideTransitionPage<void>(
              key: state.pageKey,
              child: BlocProvider(
                create: (_) => getIt<VerifyEmailCubit>()..initialize(),
                child: const VerifyEmailScreen(),
              ),
            ),
          ),
          GoRoute(
            path: '/${AppRouterNames.forgotPassword}',
            name: AppRouterNames.forgotPassword,
            pageBuilder: (context, state) => FadeSlideTransitionPage<void>(
              key: state.pageKey,
              child: BlocProvider(
                create: (_) => getIt<PasswordResetCubit>(),
                child: ForgotPasswordScreen(
                  initialEmail: state.uri.queryParameters['email'] ?? '',
                ),
              ),
            ),
          ),
          GoRoute(
            path: '/${AppRouterNames.wave}',
            name: AppRouterNames.wave,
            pageBuilder: (context, state) => DesktopTabTransitionPage<void>(
              key: state.pageKey,
              child: const WaveScreen(),
            ),
          ),
          GoRoute(
            path: '/${AppRouterNames.moodMap}',
            name: AppRouterNames.moodMap,
            pageBuilder: (context, state) {
              final initialTarget = state.extra is MoodPoint
                  ? state.extra as MoodPoint
                  : null;
              final pickTarget =
                  initialTarget != null ||
                  state.uri.queryParameters['pick'] == '1';
              return FadeSlideTransitionPage<MoodPoint>(
                key: state.pageKey,
                child: BlocProvider(
                  create: (_) {
                    final cubit = getIt<MoodMapCubit>()..initialize();
                    if (initialTarget != null) {
                      cubit.setTarget(
                        initialTarget.valence,
                        initialTarget.arousal,
                      );
                    }
                    return cubit;
                  },
                  child: MoodMapPage(pickTarget: pickTarget),
                ),
              );
            },
          ),
        ],
      ),
    ],
    errorBuilder: (context, state) => Scaffold(
      appBar: AppBar(
        leading: BackButton(
          onPressed: () => context.goNamed(AppRouterNames.home),
        ),
      ),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            context.tr(
              'errors.app',
              namedArgs: {'message': state.error?.message ?? ''},
            ),
            textAlign: TextAlign.center,
          ),
        ),
      ),
    ),
  );
}
