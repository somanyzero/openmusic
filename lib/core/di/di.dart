import 'package:owlsonic/core/services/playback/availability_lookup.dart';
import 'package:owlsonic/core/services/playback/catalog_query_stream_resolver.dart';
import 'package:owlsonic/core/services/connected_accounts/connected_account_sync_service.dart';
import 'package:owlsonic/core/services/connected_accounts/connectors/soundcloud_account_connector.dart';
import 'package:owlsonic/core/services/connected_accounts/connectors/spotify_account_connector.dart';
import 'package:owlsonic/core/services/connected_accounts/connectors/yandex_music_account_connector.dart';
import 'package:owlsonic/layers/data/datasources/local/connected_accounts/connected_accounts_drift_store.dart';
import 'package:owlsonic/layers/domain/entities/connected_accounts/connected_account_models.dart';
import 'package:owlsonic/core/services/ingestion/publication_status_service.dart';
import 'package:owlsonic/core/services/recommendation/similar_shared_service.dart';
import 'package:owlsonic/core/services/cloud/account_track_service.dart';
import 'package:owlsonic/core/services/cloud/shared_save_service.dart';
import 'package:owlsonic/layers/data/repositories/drift_playlist_archive_repository.dart';
import 'package:owlsonic/layers/data/repositories/mixed_playlist_service.dart';
import 'package:owlsonic/layers/domain/repositories/playlist_archive_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_preference_repository.dart';
import 'package:owlsonic/layers/domain/services/playlist_smart_cleanup_service.dart';
import 'package:owlsonic/core/services/recommendation/wave_feedback_store.dart';
import 'package:owlsonic/core/network/owlsonic/client_capabilities.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/audio_player/shared_stream_source_factory.dart';
import 'package:owlsonic/core/services/audio_player/ranged_provider_audio_source.dart';
import 'package:owlsonic/core/services/cloud/external_play_reporter.dart';
import 'package:owlsonic/core/services/cloud/playback_progress_reporter.dart';
import 'package:owlsonic/core/services/cloud/server_capabilities_service.dart';
import 'package:owlsonic/core/services/cloud/sync_view.dart';
import 'package:owlsonic/core/services/ingestion/audio_ingestion_service.dart';
import 'package:owlsonic/core/services/ingestion/audio_ingestion_worker.dart';
import 'package:owlsonic/core/services/ingestion/post_download_actions.dart';
import 'package:owlsonic/core/services/ingestion/file_digest_service.dart';
import 'package:owlsonic/core/services/ingestion/ingestion_policy.dart';
import 'package:owlsonic/core/services/ingestion/sharing_service.dart';
import 'package:owlsonic/core/services/playback/owlsonic_shared_gateway.dart';
import 'package:owlsonic/core/services/playback/shared_playback_launcher.dart';
import 'package:owlsonic/core/services/playback/search_preview_launcher.dart';
import 'package:owlsonic/core/services/playback/shared_source_resolver.dart';
import 'package:owlsonic/core/services/recommendation/unsaved_wave_source.dart';
import 'package:owlsonic/core/services/recommendation/wave_candidate_source.dart';
import 'package:owlsonic/core/services/recommendation/wave_mix_settings.dart';
import 'package:owlsonic/layers/data/datasources/local/ingestion/audio_ingestion_job_store.dart';
import 'package:owlsonic/layers/data/datasources/local/shared_playable/shared_playable_snapshot_store.dart';
import 'package:owlsonic/layers/data/datasources/remote/owlsonic/owlsonic_sync_parser.dart';
import 'package:owlsonic/layers/data/repositories/external_library_repository.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic_catalog_repository.dart';
import 'package:owlsonic/layers/domain/repositories/catalog_repository.dart';
import 'package:owlsonic/layers/domain/repositories/owlsonic2_ports.dart';
import 'package:owlsonic/layers/presentation/features/catalog/bloc/catalog_search_cubit.dart';
import 'dart:async';
import 'dart:io';

import 'package:owlsonic/layers/presentation/features/home/bloc/home_feed_cubit.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:get_it/get_it.dart';
import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/core/services/download/download_worker.dart';
import 'package:owlsonic/core/services/music_analysis/music_analysis_model_registry.dart';
import 'package:owlsonic/core/services/lyrics/lyrics_backfill_service.dart';
import 'package:owlsonic/core/services/lyrics/lyrics_config.dart';
import 'package:owlsonic/core/services/lyrics/lyrics_resolution_worker.dart';
import 'package:owlsonic/core/services/lyrics/lyrics_resolver.dart';
import 'package:owlsonic/core/services/research/lyrics_semantic_research_service.dart';
import 'package:owlsonic/core/services/recommendation/mood_wave_config.dart';
import 'package:owlsonic/core/services/recommendation/mood_wave_engine.dart';
import 'package:owlsonic/core/services/recommendation/wave_playability.dart';
import 'package:owlsonic/core/services/recommendation/track_wave_config.dart';
import 'package:owlsonic/core/services/recommendation/track_wave_engine.dart';
import 'package:owlsonic/core/services/recommendation/artist_wave_config.dart';
import 'package:owlsonic/core/services/recommendation/artist_wave_engine.dart';
import 'package:owlsonic/core/services/recommendation/wave_recommendation_config.dart';
import 'package:owlsonic/core/services/recommendation/wave_recommendation_engine.dart';
import 'package:owlsonic/core/services/track_identity/sha256_track_content_identity_service.dart';
import 'package:owlsonic/core/services/track_external_actions_service.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/artist/artist_local_data_source.dart';
import 'package:owlsonic/layers/data/datasources/local/artist/drift/artist_drift_local_source.dart';
import 'package:owlsonic/layers/data/datasources/local/download_task/download_task_local_data_source.dart';
import 'package:owlsonic/layers/data/datasources/local/download_task/drift/download_task_drift_local_source.dart';
import 'package:owlsonic/layers/data/datasources/local/playlist/drift/playlist_drift_local_source.dart';
import 'package:owlsonic/layers/data/datasources/local/playlist/playlist_local_data_source.dart';
import 'package:owlsonic/layers/data/datasources/local/track/drift/track_drift_local_source.dart';
import 'package:owlsonic/layers/data/datasources/local/track/track_local_data_source.dart';
import 'package:owlsonic/core/services/audio_player/audio_player_service.dart';
import 'package:owlsonic/core/services/audio_player/playback_command_bus_impl.dart';
import 'package:owlsonic/core/services/playback/just_audio_adapter.dart';
import 'package:owlsonic/core/services/playback/playback_controller.dart';
import 'package:owlsonic/core/services/playback/playback_resolver.dart';
import 'package:owlsonic/layers/domain/services/wave_scope.dart';
import 'package:owlsonic/layers/domain/repositories/playback_command_bus.dart';
import 'package:owlsonic/layers/data/datasources/local/listening_summary/drift/listening_summary_drift_local_source.dart';
import 'package:owlsonic/layers/data/datasources/local/listening_summary/listening_summary_local_data_source.dart';
import 'package:owlsonic/layers/data/datasources/remote/local_file_track_source.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:owlsonic/core/services/cloud/cloud_duplicate_cleaner.dart';
import 'package:owlsonic/layers/data/datasources/lyrics/catalog_metadata_canonicalizer.dart';
import 'package:owlsonic/layers/data/datasources/lyrics/embedded_lyrics_metadata_reader.dart';
import 'package:owlsonic/layers/data/datasources/lyrics/embedded_lyrics_provider.dart';
import 'package:owlsonic/layers/data/datasources/lyrics/lrclib_lyrics_provider.dart';
import 'package:owlsonic/layers/data/datasources/lyrics/server_lyrics_provider.dart';
import 'package:owlsonic/layers/data/datasources/lyrics/netease_lyrics_provider.dart';
import 'package:owlsonic/layers/data/datasources/lyrics/ovh_lyrics_provider.dart';
import 'package:owlsonic/layers/data/datasources/lyrics/sidecar_lrc_lyrics_provider.dart';
import 'package:owlsonic/layers/data/repositories/remote_album_lookup_repository.dart';
import 'package:owlsonic/layers/data/repositories/remote_artist_catalog_repository.dart';
import 'package:owlsonic/layers/domain/repositories/album_lookup_repository.dart';
import 'package:owlsonic/layers/domain/repositories/artist_catalog_repository.dart';
import 'package:owlsonic/layers/data/datasources/remote/soundcloud_track_source.dart';
import 'package:owlsonic/layers/data/datasources/remote/spotify_track_source.dart';
import 'package:owlsonic/layers/data/datasources/remote/youtube_track_source.dart';
import 'package:owlsonic/layers/data/repositories/download_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/artist_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/listening_summary_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/playlist_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/search_source_impl.dart';
import 'package:owlsonic/layers/data/repositories/track_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/track_embedding_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/listening_event_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/music_analysis_task_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/lyrics_resolution_task_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/track_lyrics_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/similarity_evaluation_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/track_removal_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/listening_checkpoint_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/playback_session_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/track_duplicate_lookup_impl.dart';
import 'package:owlsonic/layers/data/repositories/track_ingestion_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/track_temporal_embedding_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/track_download_completion_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/track_emotion_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/mood_map_repository_impl.dart';
import 'package:owlsonic/layers/domain/repositories/download_task_repository.dart';
import 'package:owlsonic/layers/domain/repositories/artist_repository.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';
import 'package:owlsonic/layers/domain/repositories/local_track_picker.dart';
import 'package:owlsonic/layers/domain/repositories/listening_summary_repository.dart';
import 'package:owlsonic/layers/domain/repositories/playlist_repository.dart';
import 'package:owlsonic/layers/domain/repositories/search_source.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_content_identity_service.dart';
import 'package:owlsonic/layers/domain/repositories/track_embedding_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_temporal_embedding_repository.dart';
import 'package:owlsonic/layers/domain/repositories/listening_event_repository.dart';
import 'package:owlsonic/layers/domain/repositories/music_analysis_task_repository.dart';
import 'package:owlsonic/layers/domain/repositories/lyrics_resolution_task_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_lyrics_repository.dart';
import 'package:owlsonic/layers/domain/repositories/similarity_evaluation_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_removal_repository.dart';
import 'package:owlsonic/layers/domain/repositories/listening_checkpoint_repository.dart';
import 'package:owlsonic/layers/domain/repositories/playback_session_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_ingestion_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_download_completion_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_emotion_repository.dart';
import 'package:owlsonic/layers/domain/repositories/mood_map_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_external_actions.dart';
import 'package:owlsonic/core/services/track_source_resolver.dart';
import 'package:owlsonic/layers/domain/usecases/add_track_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/add_track_to_playlist_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/complete_track_download_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/delete_playlist_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/get_playlist_with_tracks_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/get_artist_tracks_use_case.dart';
import 'package:owlsonic/layers/domain/repositories/local_file_scanner.dart';
import 'package:owlsonic/layers/domain/repositories/track_duplicate_lookup.dart';
import 'package:owlsonic/layers/domain/usecases/import_local_track_item_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/import_local_tracks_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/scan_local_import_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/pick_local_tracks_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/update_playlist_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/watch_playlist_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/watch_artist_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/recover_listening_checkpoint_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/restore_playback_session_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/save_listening_summary_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/save_listening_event_use_case.dart';
import 'package:owlsonic/layers/domain/services/listening_tracker.dart';
import 'package:owlsonic/layers/domain/usecases/queue_lyrics_resolution_use_case.dart';
import 'package:owlsonic/layers/presentation/features/cloud_status/cloud_status_cubit.dart';
import 'package:owlsonic/layers/presentation/features/wave/bloc/wave_readiness_cubit.dart';
import 'package:owlsonic/layers/presentation/shared/blocs/music_analysis_status/music_analysis_status_cubit.dart';
import 'package:owlsonic/layers/presentation/features/artist/bloc/artist_detail/artist_detail_bloc.dart';
import 'package:owlsonic/layers/presentation/features/import_music/bloc/import_music/import_music_cubit.dart';
import 'package:owlsonic/layers/presentation/features/import_music/bloc/import_workspace/import_workspace_cubit.dart';
import 'package:owlsonic/layers/presentation/features/playlist/bloc/playlist_detail/playlist_detail_bloc.dart';
import 'package:owlsonic/layers/presentation/features/mood_map/bloc/mood_map/mood_map_cubit.dart';
import 'package:owlsonic/core/telemetry/crash_reporter.dart';
import 'package:owlsonic/core/telemetry/analytics_tracker.dart';
import 'package:owlsonic/core/telemetry/telemetry_consent_store.dart';
import 'package:owlsonic/layers/presentation/features/telemetry/bloc/telemetry/telemetry_cubit.dart';
import 'package:owlsonic/layers/presentation/features/onboarding/onboarding_store.dart';
import 'package:owlsonic/layers/presentation/features/onboarding/bloc/onboarding_cubit.dart';

import 'package:owlsonic/core/config/owlsonic_api_config.dart';
import 'package:owlsonic/core/network/owlsonic/auth_session.dart';
import 'package:owlsonic/core/network/owlsonic/auth_token_store.dart';
import 'package:owlsonic/core/network/owlsonic/installation_identity.dart';
import 'package:owlsonic/core/network/owlsonic/pending_verification_store.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_client.dart';
import 'package:owlsonic/core/services/cloud/auto_sync_service.dart';
import 'package:owlsonic/core/services/cloud/auto_sync_settings.dart';
import 'package:owlsonic/core/services/cloud/cloud_playlist_sync.dart';
import 'package:owlsonic/core/services/cloud/cloud_playback_source.dart';
import 'package:owlsonic/core/services/cloud/cloud_audio_cache.dart';
import 'package:owlsonic/core/services/cloud/cloud_offline_library.dart';
import 'package:owlsonic/core/services/cloud/device_storage_mode_store.dart';
import 'package:owlsonic/core/services/storage/free_space_probe.dart';
import 'package:owlsonic/core/services/cloud/play_event_queue.dart';
import 'package:owlsonic/core/services/cloud/signed_url_cache.dart';
import 'package:owlsonic/core/services/cloud/sync_engine.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic_cloud_repositories.dart';
import 'package:owlsonic/layers/data/repositories/cloud_aware_repositories.dart';
import 'package:owlsonic/layers/data/repositories/cloud_local_store.dart';
import 'package:owlsonic/layers/data/repositories/cloud_upload_store.dart';
import 'package:owlsonic/core/services/cloud/cloud_import_service.dart';
import 'package:owlsonic/core/services/cloud/import_storage_preference.dart';
import 'package:owlsonic/core/services/discovery/new_releases_service.dart';
import 'package:owlsonic/core/services/cloud/local_library_migration.dart';
import 'package:owlsonic/core/services/cloud/discover_service.dart';
import 'package:owlsonic/core/services/cloud/cloud_sync_coordinator.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic_track_upload_repository.dart';
import 'package:owlsonic/layers/domain/repositories/cloud_repositories.dart';
import 'package:owlsonic/layers/presentation/features/account/bloc/cloud_account_cubit.dart';
import 'package:owlsonic/layers/presentation/features/account/bloc/password_reset_cubit.dart';
import 'package:owlsonic/layers/presentation/features/account/bloc/verify_email_cubit.dart';
import 'package:owlsonic/layers/presentation/features/account/bloc/cloud_session_cubit.dart';
import 'package:shared_preferences/shared_preferences.dart';

final getIt = GetIt.instance;

Future<void> configureDependencies({
  required String appDir,
  AppDatabase? database,
  CrashReporter crashReporter = const NoopCrashReporter(),
  AnalyticsTracker analyticsTracker = const NoopAnalyticsTracker(),
  TelemetryConsentStore? telemetryConsentStore,
  bool initialTelemetryConsent = false,
  bool initialAnalyticsConsent = false,
}) async {
  final prefs = await SharedPreferences.getInstance();
  getIt.registerSingleton<SharedPreferences>(prefs);
  // primitive
  getIt.registerSingleton<String>(appDir);
  getIt.registerSingleton<CrashReporter>(crashReporter);
  getIt.registerSingleton<AnalyticsTracker>(analyticsTracker);
  getIt.registerSingleton<TelemetryConsentStore>(
    telemetryConsentStore ?? SharedPreferencesTelemetryConsentStore(),
  );
  getIt.registerSingleton<bool>(
    initialTelemetryConsent,
    instanceName: 'initialTelemetryConsent',
  );
  getIt.registerSingleton<bool>(
    initialAnalyticsConsent,
    instanceName: 'initialAnalyticsConsent',
  );

  // datasource
  getIt.registerSingleton<AppDatabase>(
    database ?? AppDatabase(),
    dispose: (db) => db.close(),
  );

  getIt.registerLazySingleton<LocalFileTrackSource>(LocalFileTrackSource.new);
  getIt.registerLazySingleton<YoutubeTrackSource>(YoutubeTrackSource.new);
  getIt.registerLazySingleton<SoundcloudTrackSource>(
    () => SoundcloudTrackSource(youtube: getIt<YoutubeTrackSource>()),
  );
  getIt.registerLazySingleton(
    () => SpotifyTrackSource(
      youtube: getIt(),
      soundcloud: getIt<SoundcloudTrackSource>(),
      soundcloudSearch: (query) => (getIt<SearchSource>() as SearchSourceImpl)
          .searchSoundCloud(query, onlyFullStream: true),
    ),
  );
  getIt.registerLazySingleton<LocalTrackPicker>(
    () => getIt<LocalFileTrackSource>(),
  );
  getIt.registerLazySingleton<LocalFileScanner>(
    () => getIt<LocalFileTrackSource>(),
  );

  getIt.registerSingleton<TrackLocalDataSource>(
    TrackDriftLocalSource(getIt<AppDatabase>()),
  );

  getIt.registerLazySingleton<ArtistLocalDataSource>(
    () => ArtistDriftLocalSource(getIt<AppDatabase>()),
  );

  getIt.registerLazySingleton<DownloadTaskLocalDataSource>(
    () => DownloadTaskDriftLocalSource(getIt<AppDatabase>()),
  );

  getIt.registerLazySingleton<PlaylistLocalDataSource>(
    () => PlaylistDriftLocalSource(getIt<AppDatabase>()),
  );

  getIt.registerLazySingleton<ListeningSummaryLocalDataSource>(
    () => ListeningSummaryDriftLocalSource(getIt<AppDatabase>()),
  );

  // OwlSonic cloud. The client never talks to the ML worker; all requests go
  // through OwlSonicApiClient to the configured OWLSONIC_API_BASE_URL.
  getIt.registerLazySingleton(OwlSonicApiConfig.fromEnvironment);
  getIt.registerLazySingleton<AuthTokenStore>(SecureAuthTokenStore.new);
  getIt.registerLazySingleton(() => AuthSession(store: getIt()));
  getIt.registerLazySingleton(InstallationIdentity.new);
  getIt.registerLazySingleton<PendingVerificationStore>(
    SharedPreferencesPendingVerificationStore.new,
  );
  getIt.registerLazySingleton(
    () => OwlSonicApiClient(config: getIt(), session: getIt()),
  );
  getIt.registerLazySingleton(() => OwlSonic2Api(getIt()));
  getIt.registerLazySingleton<OwlSonic2ClientPort>(() => getIt<OwlSonic2Api>());
  // Cloud-first source choice for tracks that have a provider identity. The
  // lookup runs only while the server says shared playback is on.
  getIt.registerLazySingleton(
    () => SharedSourceResolver(
      gateway: OwlSonicSharedGateway(
        getIt<OwlSonic2Api>(),
        supportedContainers: defaultSupportedContainers(
          isApple: Platform.isIOS || Platform.isMacOS,
        ),
        isEnabled: () => getIt<ServerCapabilitiesService>().isEnabled(
          ServerFeature.sharedPlayback,
        ),
        onRouteNotFound: () => unawaited(
          getIt<ServerCapabilitiesService>().onGatedRouteNotFound(),
        ),
      ),
      isCapabilityKnown: () =>
          getIt<ServerCapabilitiesService>().state.value.known,
      capabilityChanges: getIt<ServerCapabilitiesService>().state,
    ).followAccount(getIt<AccountScope>()),
    dispose: (resolver) => resolver.dispose(),
  );
  getIt.registerLazySingleton(
    () => SharedPlayableSnapshotStore(getIt<AppDatabase>()),
  );
  getIt.registerLazySingleton(
    () => SharedPlaybackLauncher(
      resolver: getIt<SharedSourceResolver>(),
      snapshots: getIt<SharedPlayableSnapshotStore>(),
    ),
  );
  getIt.registerLazySingleton(
    () => WaveCandidateSource(
      api: getIt<OwlSonic2Api>(),
      scope: getIt<AccountScope>(),
      isEnabled: () => getIt<ServerCapabilitiesService>().isEnabled(
        ServerFeature.waveCandidates,
      ),
    ),
  );
  getIt.registerFactory(
    () => HomeFeedCubit(
      api: getIt<OwlSonic2ClientPort>(),
      scope: getIt<AccountScope>(),
      isEnabled: () =>
          getIt<ServerCapabilitiesService>().isEnabled(ServerFeature.home),
    ),
  );
  getIt.registerLazySingleton(
    () => ExternalLibraryRepository(
      api: getIt<OwlSonic2Api>(),
      store: getIt<CloudLocalStore>(),
      isEnabled: () => getIt<ServerCapabilitiesService>().isEnabled(
        ServerFeature.unifiedLibrary,
      ),
      requestSync: () => unawaited(getIt<CloudSyncCoordinator>().requestSync()),
      capabilities: () => getIt<SyncViewPolicy>().capabilities,
    ),
  );
  getIt.registerLazySingleton<ExternalLibraryPort>(
    () => getIt<ExternalLibraryRepository>(),
  );
  getIt.registerLazySingleton(
    () => SharedSaveService(
      library: getIt<ExternalLibraryRepository>(),
      scope: getIt<AccountScope>(),
    ),
  );
  getIt.registerLazySingleton(
    () => SimilarSharedService(
      api: getIt<OwlSonic2Api>(),
      scope: getIt<AccountScope>(),
      snapshots: getIt<SharedPlayableSnapshotStore>(),
      isEnabled: () => getIt<ServerCapabilitiesService>().isEnabled(
        ServerFeature.waveCandidates,
      ),
      blockedIds: () => getIt<WaveFeedbackStore>().blocked.value,
    ),
  );
  getIt.registerLazySingleton(
    () => AvailabilityLookup(
      api: getIt<OwlSonic2Api>(),
      scope: getIt<AccountScope>(),
      isEnabled: () => getIt<ServerCapabilitiesService>().isEnabled(
        ServerFeature.sharedPlayback,
      ),
      capabilityChanges: getIt<ServerCapabilitiesService>().state,
    ),
    dispose: (lookup) => lookup.dispose(),
  );
  getIt.registerLazySingleton(() => WaveMixSettings()..load());
  getIt.registerLazySingleton(
    () => WaveFeedbackStore(
      scope: getIt<AccountScope>(),
      onSharedFeedback: (assetId, blocked) async {
        if (!getIt<ServerCapabilitiesService>().isEnabled(
          ServerFeature.waveCandidates,
        )) {
          return;
        }
        final api = getIt<OwlSonic2Api>();
        if (blocked) {
          await api.putWaveFeedback(assetId, WaveFeedbackSignal.dontRecommend);
        } else {
          await api.deleteWaveFeedback(assetId);
        }
      },
    )..load(),
  );
  getIt.registerLazySingleton<UnsavedWaveSource>(
    () => ServerUnsavedWaveSource(
      candidates: getIt<WaveCandidateSource>(),
      snapshots: getIt<SharedPlayableSnapshotStore>(),
      embeddings: getIt<TrackEmbeddingRepository>(),
    ),
  );
  getIt.registerLazySingleton(
    () => ExternalPlayReporter(
      db: getIt<AppDatabase>(),
      api: getIt<OwlSonic2Api>(),
      scope: getIt<AccountScope>(),
      isEnabled: () => getIt<ServerCapabilitiesService>().isEnabled(
        ServerFeature.unifiedLibrary,
      ),
    ),
  );
  getIt.registerLazySingleton(
    () => PlaybackProgressReporter(
      api: getIt<OwlSonic2Api>(),
      scope: getIt<AccountScope>(),
      isEnabled: () =>
          getIt<ServerCapabilitiesService>().isEnabled(ServerFeature.home),
    ),
  );
  // Contribution of fetched provider audio (never blocks playback).
  getIt.registerLazySingleton(
    () => IngestionPolicyController(IngestionPolicyStore())..load(),
  );
  getIt.registerLazySingleton(
    () => AudioIngestionWorker(
      store: getIt<AudioIngestionJobStore>(),
      api: getIt<OwlSonic2Api>(),
      digests: FileDigestService(appDir: getIt<String>()),
      scope: getIt<AccountScope>(),
      settings: () => getIt<IngestionPolicyController>().current.value,
      conditions: () async => DeviceConditions(
        network: networkKindOf(await Connectivity().checkConnectivity()),
        playbackActive: getIt<AudioPlayerService>().rawPlayer.playing,
      ),
      cellular: CellularUsageLedger(),
      ingestionEnabled: () => getIt<ServerCapabilitiesService>().isEnabled(
        ServerFeature.sharedIngestion,
      ),
      maxUploadBytes: () => getIt<ServerCapabilitiesService>()
          .state
          .value
          .capabilities
          .limits
          ?.maxUploadBytes,
    ),
    dispose: (worker) => worker.dispose(),
  );
  getIt.registerLazySingleton(
    () => SharingService(
      api: getIt<OwlSonic2Api>(),
      scope: getIt<AccountScope>(),
      autoPublish: () => getIt<ServerCapabilitiesService>()
          .state
          .value
          .capabilities
          .sharingAutoPublish,
      onOptedIn: () => getIt<AudioIngestionService>().onSharingOptedIn(),
      onWithdrawn: () => getIt<AudioIngestionService>().onSharingWithdrawn(),
    ),
  );
  getIt.registerLazySingleton(
    () => PublicationStatusService(
      api: getIt<OwlSonic2Api>(),
      scope: getIt<AccountScope>(),
    ),
  );
  getIt.registerLazySingleton(
    () => AudioIngestionService(
      store: getIt<AudioIngestionJobStore>(),
      worker: getIt<AudioIngestionWorker>(),
      scope: getIt<AccountScope>(),
      sharingOn: () => getIt<SharingService>().isOn,
      serverEnabled: () => getIt<ServerCapabilitiesService>().isEnabled(
        ServerFeature.sharedIngestion,
      ),
      connectivityChanges: Connectivity().onConnectivityChanged.map((_) {}),
    ),
    dispose: (service) => service.dispose(),
  );
  // The sync view: what this build can apply AND the server advertises.
  getIt.registerLazySingleton(
    () => SyncViewPolicy(
      declarable: declarableCapabilities(
        supportsEvent: OwlSonicSyncParser.supports,
      ),
      serverTokens: () {
        final state = getIt<ServerCapabilitiesService>().state.value;
        return state.known ? state.capabilities.syncCapabilities : null;
      },
    ),
  );
  getIt.registerLazySingleton(
    () => ServerCapabilitiesService(
      fetch: getIt<OwlSonic2Api>().capabilities,
      scope: getIt<AccountScope>(),
    ),
  );
  getIt.registerLazySingleton<CatalogRepository>(
    () => OwlSonicCatalogRepository(client: getIt()),
  );
  getIt.registerFactory(() => CatalogSearchCubit(repository: getIt()));
  getIt.registerLazySingleton<CloudAuthRepository>(
    () => OwlSonicAuthRepository(
      client: getIt(),
      identity: getIt(),
      pending: getIt(),
    ),
  );
  getIt.registerLazySingleton<CloudAccountRepository>(
    () => OwlSonicAccountRepository(getIt()),
  );
  getIt.registerLazySingleton<OwlSonicLibraryRepository>(
    () => OwlSonicLibraryRepository(getIt()),
  );
  getIt.registerLazySingleton<CloudLibraryRepository>(
    () => getIt<OwlSonicLibraryRepository>(),
  );
  getIt.registerLazySingleton<CloudProviderClaimRepository>(
    () => getIt<OwlSonicLibraryRepository>(),
  );
  getIt.registerLazySingleton<CloudPlaylistRepository>(
    () => OwlSonicPlaylistRepository(
      getIt(),
      capabilities: () => getIt<SyncViewPolicy>().capabilities,
    ),
  );
  getIt.registerLazySingleton<CloudHistoryRepository>(
    () => OwlSonicHistoryRepository(getIt()),
  );
  getIt.registerLazySingleton<CloudDiscoverRepository>(
    () => OwlSonicDiscoverRepository(getIt()),
  );
  getIt.registerLazySingleton<CloudSyncRepository>(
    () => OwlSonicSyncRepository(
      getIt(),
      capabilities: () => getIt<SyncViewPolicy>().capabilities,
    ),
  );
  getIt.registerLazySingleton<CloudTrackUploadRepository>(
    () => OwlSonicTrackUploadRepository(getIt(), enableScalableUpload: true),
  );
  getIt.registerLazySingleton(
    () => PlayEventQueue(
      store: SharedPreferencesPlayEventStore(),
      history: getIt(),
      session: getIt(),
      accountId: () => getIt<CloudSyncCoordinator>().currentAccountId,
    ),
  );
  getIt.registerLazySingleton(
    () => SignedUrlCache(
      fetch: (trackId) => getIt<CloudLibraryRepository>().playbackUrl(trackId),
    ),
    instanceName: 'cloudPlaybackUrls',
  );
  getIt.registerLazySingleton(
    () => CloudAudioCache(
      directory: () async => Directory(
        p.join((await getApplicationCacheDirectory()).path, 'cloud_audio'),
      ),
      playbackUrl: (trackId) async => (await getIt<SignedUrlCache>(
        instanceName: 'cloudPlaybackUrls',
      ).get(trackId)).url,
      space: const PlatformFreeSpaceProbe(),
    ),
  );
  getIt.registerLazySingleton(
    () => CloudPlaybackSourceSelector(
      playbackUrls: getIt<SignedUrlCache>(instanceName: 'cloudPlaybackUrls'),
      audioCache: getIt<CloudAudioCache>(),
      // Offline mode downloads the whole library itself.
      cacheStreamed: () =>
          getIt<DeviceStorageModeStore>().effective == DeviceStorageMode.stream,
    ),
  );
  getIt.registerLazySingleton(
    () => SignedUrlCache(
      fetch: (trackId) => getIt<CloudLibraryRepository>().artworkUrl(trackId),
    ),
    instanceName: 'cloudArtworkUrls',
  );
  getIt.registerLazySingleton(
    () => CloudLocalStore(getIt<AppDatabase>(), waveScope: getIt<WaveScope>()),
  );
  getIt.registerLazySingleton(() => CloudUploadStore(getIt<AppDatabase>()));
  bool cloudEnabled() =>
      getIt<OwlSonicApiConfig>().isConfigured &&
      getIt<AuthSession>().isSignedIn;
  getIt.registerLazySingleton(
    () => CloudMutationContext(
      store: getIt(),
      isEnabled: cloudEnabled,
      requestSync: () => unawaited(getIt<CloudSyncCoordinator>().requestSync()),
      autoSyncEnabled: () => getIt<AutoSyncSettings>().current.value.enabled,
    ),
  );
  getIt.registerLazySingleton(
    () => AccountScope()
      ..addListener((previous, next) {
        // The outgoing account's in-flight contributions stop being current
        // (their handles are fenced); free their leases so they resume when it
        // returns.
        if (previous != null) {
          unawaited(getIt<AudioIngestionJobStore>().releaseLeasesFor(previous));
        }
      }),
  );
  getIt.registerLazySingleton(
    () => AudioIngestionJobStore(getIt<AppDatabase>()),
  );
  getIt.registerLazySingleton(AutoSyncSettings.new);
  getIt.registerLazySingleton(
    () => LocalLibrarySyncConsentStore(prefs: getIt<SharedPreferences>()),
  );
  getIt.registerLazySingleton<NetworkProbe>(ConnectivityNetworkProbe.new);
  getIt.registerLazySingleton(
    () => AutoSyncPolicy(
      settings: getIt<AutoSyncSettings>(),
      network: getIt<NetworkProbe>(),
    ),
  );
  getIt.registerLazySingleton(
    () => CloudDuplicateCleaner(
      db: getIt<AppDatabase>(),
      store: getIt<CloudLocalStore>(),
      session: getIt<AuthSession>(),
      remoteLibrary: getIt<CloudLibraryRepository>(),
    ),
  );
  getIt.registerLazySingleton(
    () => CloudSyncCoordinator(
      session: getIt(),
      analytics: getIt(),
      configured: getIt<OwlSonicApiConfig>().isConfigured,
      account: getIt(),
      remote: getIt(),
      local: getIt(),
      owner: SharedPreferencesCloudAccountOwnerStore(),
      cursorsFor: (accountId) =>
          SharedPreferencesSyncCursorStore(accountId: accountId),
      onOwnerChanged: getIt<AccountScope>().change,
      viewsFor: (accountId) =>
          SharedPreferencesSyncViewStore(accountId: accountId),
      viewPolicy: getIt<SyncViewPolicy>(),
      autoRetryBaseDelay: const Duration(seconds: 5),
      networkChanges: getIt<AutoSyncPolicy>().networkChanges,
      prepare: () async {
        final capabilities = getIt<ServerCapabilitiesService>();
        if (!capabilities.state.value.known) {
          await capabilities.refresh().timeout(
            const Duration(seconds: 3),
            onTimeout: () {},
          );
        }
      },
      epochsFor: (accountId) =>
          SharedPreferencesSyncSupportEpochStore(accountId: accountId),
      snapshotPendingFor: (accountId) =>
          SharedPreferencesSyncSnapshotPendingStore(accountId: accountId),
      afterSync: [
        () async {
          await getIt<CloudDuplicateCleaner>().run();
        },
        () => getIt<PlayEventQueue>().flush(),
        () async => unawaited(getIt<CloudImportService>().resumePending()),
        () async => unawaited(getIt<CloudOfflineLibrary>().run()),
        () async => unawaited(getIt<AutoSyncService>().run()),
        () async {
          // Learn whether sharing is on, then let pending contributions run.
          if (getIt<ServerCapabilitiesService>().isEnabled(
            ServerFeature.unifiedLibrary,
          )) {
            unawaited(getIt<ExternalPlayReporter>().flush());
          }
          if (getIt<ServerCapabilitiesService>().isEnabled(
            ServerFeature.sharedIngestion,
          )) {
            await getIt<SharingService>().refresh();
            getIt<AudioIngestionService>().kick();
          }
        },
      ],
      afterPurge: [
        () => getIt<CloudOfflineLibrary>().onSignedOut(),
        () => getIt<CloudAudioCache>().clear(),
        () => getIt<PlayEventQueue>().clear(),
        () async =>
            getIt<SignedUrlCache>(instanceName: 'cloudPlaybackUrls').clear(),
        () async =>
            getIt<SignedUrlCache>(instanceName: 'cloudArtworkUrls').clear(),
      ],
    ),
    dispose: (coordinator) => coordinator.dispose(),
  );
  getIt.registerLazySingleton(
    () => ImportStoragePreference(getIt<SharedPreferences>()),
    dispose: (pref) => pref.dispose(),
  );
  getIt.registerLazySingleton(
    () => NewReleasesService(
      prefs: getIt<SharedPreferences>(),
      snapshots: getIt<SharedPlayableSnapshotStore>(),
    ),
  );
  getIt.registerLazySingleton(
    () => CloudImportService(
      session: getIt(),
      configured: getIt<OwlSonicApiConfig>().isConfigured,
      uploader: getIt(),
      uploads: getIt(),
      local: getIt(),
      policy: getIt<AutoSyncPolicy>(),
      keepLocalAudio: () =>
          getIt<ImportStoragePreference>().keepLocalCopy.value,
      onLibraryChanged: () =>
          unawaited(getIt<CloudSyncCoordinator>().requestSync()),
    ),
  );
  getIt.registerLazySingleton(
    () => CloudPlaylistSync(
      store: getIt(),
      remote: getIt(),
      session: getIt<AuthSession>(),
      scope: getIt<AccountScope>(),
    ),
  );
  getIt.registerLazySingleton(
    () => AutoSyncService(
      session: getIt(),
      policy: getIt<AutoSyncPolicy>(),
      tracks: getIt<LocalLibraryMigration>(),
      playlists: getIt<CloudPlaylistSync>(),
      configured: getIt<OwlSonicApiConfig>().isConfigured,
      scope: getIt<AccountScope>(),
      consent: getIt<LocalLibrarySyncConsentStore>(),
    ),
    dispose: (service) => service.dispose(),
  );

  // repositories

  getIt.registerLazySingleton<TrackRepository>(
    () => CloudAwareTrackRepository(
      local: TrackRepositoryImpl(
        localDataSource: getIt<TrackLocalDataSource>(),
      ),
      remote: getIt(),
      cloud: getIt(),
    ),
  );

  getIt.registerLazySingleton<TrackPreferenceRepository>(
    () => TrackRepositoryImpl(localDataSource: getIt<TrackLocalDataSource>()),
  );

  getIt.registerLazySingleton<PlaylistArchiveRepository>(
    () => DriftPlaylistArchiveRepository(
      database: getIt<AppDatabase>(),
      scope: getIt<AccountScope>(),
      tracks: getIt<TrackRepository>(),
    ),
  );

  getIt.registerLazySingleton<PlaylistSmartCleanupService>(
    () => PlaylistSmartCleanupService(
      tracks: getIt<TrackRepository>(),
      listeningEvents: getIt<ListeningEventRepository>(),
      moods: getIt<MoodMapRepository>(),
      archive: getIt<PlaylistArchiveRepository>(),
      downloadTasks: getIt<DownloadTaskRepository>(),
      fileExists: (storedPath) async {
        final uri = Uri.tryParse(storedPath);
        final raw = uri?.scheme == 'file' ? uri!.toFilePath() : storedPath;
        final resolved = p.isAbsolute(raw) ? raw : p.join(getIt<String>(), raw);
        return File(resolved).exists();
      },
    ),
  );

  getIt.registerLazySingleton<TrackEmbeddingRepository>(
    () => TrackEmbeddingRepositoryImpl(getIt<AppDatabase>()),
  );
  getIt.registerLazySingleton<TrackTemporalEmbeddingRepository>(
    () => TrackTemporalEmbeddingRepositoryImpl(getIt<AppDatabase>()),
  );
  getIt.registerLazySingleton<TrackEmotionRepository>(
    () => TrackEmotionRepositoryImpl(getIt<AppDatabase>()),
  );
  getIt.registerLazySingleton<MusicAnalysisTaskRepository>(
    () => MusicAnalysisTaskRepositoryImpl(getIt<AppDatabase>()),
  );
  getIt.registerLazySingleton<TrackLyricsRepository>(
    () => TrackLyricsRepositoryImpl(getIt<AppDatabase>()),
  );
  getIt.registerLazySingleton<LyricsResolutionTaskRepository>(
    () => LyricsResolutionTaskRepositoryImpl(getIt<AppDatabase>()),
  );
  getIt.registerLazySingleton<SimilarityEvaluationRepository>(
    () => SimilarityEvaluationRepositoryImpl(getIt<AppDatabase>()),
  );

  getIt.registerLazySingleton<ListeningEventRepository>(
    () => ListeningEventRepositoryImpl(getIt<AppDatabase>()),
  );

  getIt.registerLazySingleton<ArtistRepository>(
    () => ArtistRepositoryImpl(
      localDataSource: getIt<ArtistLocalDataSource>(),
      trackRepository: getIt<TrackRepository>(),
    ),
  );

  getIt.registerLazySingleton<TrackRemovalRepository>(
    () => CloudAwareTrackRemovalRepository(
      local: TrackRemovalRepositoryImpl(
        database: getIt<AppDatabase>(),
        appDir: getIt<String>(),
      ),
      remote: getIt(),
      cloud: getIt(),
    ),
  );

  getIt.registerLazySingleton<ListeningCheckpointRepository>(
    () => ListeningCheckpointRepositoryImpl(getIt<AppDatabase>()),
  );

  // With a backend, whose Waves are usable is only known once the persisted
  // session was read (CloudSyncCoordinator.start); without one it is the device.
  getIt.registerLazySingleton<WaveScope>(
    () => getIt<OwlSonicApiConfig>().isConfigured
        ? WaveScope.pending()
        : WaveScope(),
  );
  getIt.registerLazySingleton<PlaybackSessionRepository>(
    () => PlaybackSessionRepositoryImpl(
      getIt<AppDatabase>(),
      waveScope: getIt<WaveScope>(),
    ),
  );

  getIt.registerLazySingleton(
    () => MixedPlaylistService(
      remote: getIt<CloudPlaylistRepository>(),
      api: getIt<OwlSonic2Api>(),
      cloud: getIt<CloudMutationContext>(),
    ),
  );
  getIt.registerLazySingleton<MixedPlaylistPort>(
    () => getIt<MixedPlaylistService>(),
  );
  getIt.registerLazySingleton<PlaylistRepository>(
    () => CloudAwarePlaylistRepository(
      local: PlaylistRepositoryImpl(localDataSource: getIt()),
      remote: getIt(),
      cloud: getIt(),
    ),
  );

  getIt.registerLazySingleton<ListeningSummaryRepository>(
    () => CloudAwareListeningSummaryRepository(
      local: ListeningSummaryRepositoryImpl(localDataSource: getIt()),
      queue: getIt(),
      isEnabled: cloudEnabled,
    ),
  );

  getIt.registerSingleton<DownloadTaskRepository>(
    DownloadTaskRepositoryImpl(
      localDataSource: getIt<DownloadTaskLocalDataSource>(),
    ),
  );

  getIt.registerLazySingleton<TrackIngestionRepository>(
    () => TrackIngestionRepositoryImpl(
      database: getIt<AppDatabase>(),
      trackLocalDataSource: getIt<TrackLocalDataSource>(),
    ),
  );

  getIt.registerLazySingleton<TrackDuplicateLookup>(
    () => TrackDuplicateLookupImpl(
      database: getIt<AppDatabase>(),
      trackLocalDataSource: getIt<TrackLocalDataSource>(),
    ),
  );

  getIt.registerLazySingleton<TrackDownloadCompletionRepository>(
    () => TrackDownloadCompletionRepositoryImpl(getIt<AppDatabase>()),
  );

  getIt.registerLazySingleton<SearchSource>(
    () => SearchSourceImpl(
      soundcloudTrackSource: getIt(),
      youtubeTrackSource: getIt(),
    ),
  );

  // services

  getIt.registerLazySingleton(() => LyricsConfig());
  getIt.registerLazySingleton(
    () => MusicAnalysisModelRegistry(
      prefs: getIt<SharedPreferences>(),
      cloudModels: getIt<CloudLocalStore>().cloudModels,
    ),
  );
  getIt.registerLazySingleton<MoodMapRepository>(
    () => CloudAwareMoodMapRepository(
      local: MoodMapRepositoryImpl(
        database: getIt(),
        tracks: getIt(),
        emotions: getIt(),
        registry: getIt(),
      ),
      remote: getIt(),
      cloud: getIt(),
    ),
  );
  getIt.registerLazySingleton<TrackContentIdentityService>(
    Sha256TrackContentIdentityService.new,
  );

  getIt.registerLazySingleton(
    () => TrackSourceResolver([
      getIt<LocalFileTrackSource>(),
      getIt<SoundcloudTrackSource>(),
      getIt<YoutubeTrackSource>(),
      getIt<SpotifyTrackSource>(),
    ]),
  );
  getIt.registerLazySingleton(
    () => QueueLyricsResolutionUseCase(getIt<LyricsResolutionTaskRepository>()),
  );
  getIt.registerLazySingleton<EmbeddedLyricsMetadataReader>(
    () => FfprobeEmbeddedLyricsMetadataReader(appDirectory: getIt<String>()),
  );
  getIt.registerLazySingleton<EmbeddedLyricsProvider>(
    () => EmbeddedLyricsProvider(metadataReader: getIt()),
  );
  getIt.registerLazySingleton<SidecarLrcLyricsProvider>(
    () => SidecarLrcLyricsProvider(appDirectory: getIt<String>()),
  );
  getIt.registerLazySingleton<ServerLyricsProvider>(
    () => ServerLyricsProvider(api: getIt(), session: getIt()),
  );
  getIt.registerLazySingleton<LrclibLyricsProvider>(
    () => LrclibLyricsProvider(
      baseUrl: getIt<LyricsConfig>().baseUrl,
      minimumRequestInterval: getIt<LyricsConfig>().requestDelay,
      enableBroadQueryFallback: true,
    ),
  );
  getIt.registerLazySingleton<CatalogMetadataCanonicalizer>(
    CatalogMetadataCanonicalizer.new,
  );
  getIt.registerLazySingleton<NeteaseLyricsProvider>(NeteaseLyricsProvider.new);
  getIt.registerLazySingleton<OvhLyricsProvider>(OvhLyricsProvider.new);
  getIt.registerLazySingleton<LyricsResolver>(
    () => LyricsResolver(
      tracks: getIt(),
      lyrics: getIt(),
      providers: [
        getIt<EmbeddedLyricsProvider>(),
        getIt<SidecarLrcLyricsProvider>(),
        getIt<ServerLyricsProvider>(),
        getIt<LrclibLyricsProvider>(),
        getIt<NeteaseLyricsProvider>(),
        getIt<OvhLyricsProvider>(),
      ],
      canonicalizer: getIt<CatalogMetadataCanonicalizer>(),
      onLyricsResolved: getIt<ServerLyricsProvider>().contribute,
      config: getIt(),
    ),
  );
  getIt.registerLazySingleton<AlbumLookupRepository>(
    () => RemoteAlbumLookupRepository(tracks: getIt<TrackRepository>()),
  );
  getIt.registerLazySingleton<ArtistCatalogRepository>(
    () => RemoteArtistCatalogRepository(tracks: getIt<TrackRepository>()),
  );
  getIt.registerLazySingleton<LyricsBackfill>(
    () => LyricsBackfillService(
      tracks: getIt(),
      lyrics: getIt(),
      tasks: getIt(),
      config: getIt(),
    ),
  );
  getIt.registerLazySingleton(
    () => LyricsResolutionWorker(
      tasks: getIt(),
      resolver: getIt(),
      backfill: getIt(),
      config: getIt(),
    ),
  );
  getIt.registerLazySingleton(
    () => LyricsSemanticResearchService(
      tracks: getIt(),
      lyrics: getIt(),
      embeddings: getIt(),
      registry: getIt(),
    ),
  );

  getIt.registerLazySingleton(
    () => DownloadWorker(
      downloadRepository: getIt<DownloadTaskRepository>(),
      trackResolver: getIt<TrackSourceResolver>(),
      completeDownload: getIt<CompleteTrackDownloadUseCase>(),
      analytics: getIt(),
      trackRepository: getIt<TrackRepository>(),
      appDir: getIt<String>(),
    ),
  );

  getIt.registerLazySingleton<AudioPlayerService>(
    () => AudioPlayerService(
      appDir: getIt<String>(),
      cloudPlayback: getIt<CloudPlaybackSourceSelector>(),
    ),
    dispose: (service) => service.dispose(),
  );
  getIt.registerLazySingleton<CatalogQueryStreamResolver>(
    () => CatalogQueryStreamResolver(
      searchSource: getIt<SearchSource>(),
      delegates: <String, ProviderStreamResolver>{
        'youtube': getIt<YoutubeTrackSource>(),
        'soundcloud': getIt<SoundcloudTrackSource>(),
      },
      onResolvedMedia: (trackId, media) {
        if (getIt.isRegistered<ConnectedAccountSyncService>()) {
          getIt<ConnectedAccountSyncService>().stampResolvedMedia(
            trackId,
            media,
          );
        }
      },
      onTrackPlayed: (trackId) {
        if (getIt.isRegistered<ConnectedAccountSyncService>()) {
          getIt<ConnectedAccountSyncService>().prioritizeTrack(trackId);
        }
      },
    ),
  );
  getIt.registerLazySingleton<PlaybackResolver>(
    () => PlaybackResolver(
      appDir: getIt<String>(),
      cloudEnabled: getIt<AudioPlayerService>().cloudPlayback != null,
      // Provider items are queued only after a verified shared stream was
      // found; their URL is resolved when the engine reads.
      sharedEnabled: true,
      pendingCatalogStreamsEnabled: true,
    ),
  );
  getIt.registerLazySingleton<JustAudioAdapter>(
    () => JustAudioAdapter(
      getIt<AudioPlayerService>(),
      sharedStreams: ResolverSharedStreamLocator(getIt<SharedSourceResolver>()),
      providerStreams: <String, ProviderStreamResolver>{
        'youtube': getIt<YoutubeTrackSource>(),
        'soundcloud': getIt<SoundcloudTrackSource>(),
        CatalogQueryStreamResolver.providerName:
            getIt<CatalogQueryStreamResolver>(),
      },
    ),
  );
  getIt.registerLazySingleton<SearchPreviewLauncher>(
    () => SearchPreviewLauncher(
      tracks: getIt<TrackRepository>(),
      shared: getIt<SharedPlaybackLauncher>(),
      snapshots: getIt<SharedPlayableSnapshotStore>(),
      appDir: getIt<String>(),
      providerStreams: <String, ProviderStreamResolver>{
        'youtube': getIt<YoutubeTrackSource>(),
        'soundcloud': getIt<SoundcloudTrackSource>(),
      },
      resolveFallbackMedia: getIt<SoundcloudTrackSource>().resolveFallbackMedia,
    ),
  );
  getIt.registerLazySingleton<PlaybackController>(
    () => PlaybackController(
      resolver: getIt<PlaybackResolver>(),
      adapter: getIt<JustAudioAdapter>(),
    ),
  );
  getIt.registerLazySingleton<AudioPlayerPort>(
    () => getIt<PlaybackController>(),
  );
  getIt.registerLazySingleton<PlaybackCommandBus>(
    () => PlaybackCommandBusImpl(),
  );
  getIt.registerLazySingleton<TrackExternalActions>(
    () => TrackExternalActionsService(appDirectory: getIt<String>()),
  );

  getIt.registerLazySingleton<MoodWaveConfig>(() => const MoodWaveConfig());
  getIt.registerLazySingleton(
    () => WavePlayability(
      isOnline: () async => (await Connectivity().checkConnectivity()).any(
        (result) => result != ConnectivityResult.none,
      ),
      changes: Connectivity().onConnectivityChanged.map((_) {}),
      hasCachedAudio: (trackId) => getIt<CloudAudioCache>().hasCached(trackId),
      warmUpCache: () => getIt<CloudAudioCache>().warmUp(),
    ),
    dispose: (playability) => playability.dispose(),
  );
  getIt.registerLazySingleton<MoodWaveEngine>(
    () => MoodWaveEngine(
      isPlayable: getIt<WavePlayability>().isPlayable,
      moods: getIt<MoodMapRepository>(),
      globalEmbeddings: getIt<TrackEmbeddingRepository>(),
      temporalEmbeddings: getIt<TrackTemporalEmbeddingRepository>(),
      registry: getIt<MusicAnalysisModelRegistry>(),
      config: getIt<MoodWaveConfig>(),
    ),
  );
  getIt.registerLazySingleton<TrackWaveConfig>(() => const TrackWaveConfig());
  getIt.registerLazySingleton<TrackWaveEngine>(
    () => TrackWaveEngine(
      isPlayable: getIt<WavePlayability>().isPlayable,
      tracks: getIt<TrackRepository>(),
      globalEmbeddings: getIt<TrackEmbeddingRepository>(),
      temporalEmbeddings: getIt<TrackTemporalEmbeddingRepository>(),
      registry: getIt<MusicAnalysisModelRegistry>(),
      config: getIt<TrackWaveConfig>(),
    ),
  );
  getIt.registerLazySingleton<ArtistWaveConfig>(() => const ArtistWaveConfig());
  getIt.registerLazySingleton<ArtistWaveEngine>(
    () => ArtistWaveEngine(
      isPlayable: getIt<WavePlayability>().isPlayable,
      tracks: getIt<TrackRepository>(),
      globalEmbeddings: getIt<TrackEmbeddingRepository>(),
      temporalEmbeddings: getIt<TrackTemporalEmbeddingRepository>(),
      registry: getIt<MusicAnalysisModelRegistry>(),
      config: getIt<ArtistWaveConfig>(),
    ),
  );
  getIt.registerLazySingleton<WaveContinuationConfig>(
    () => const WaveContinuationConfig(),
  );
  getIt.registerLazySingleton<WaveRecommendationEngine>(
    () => WaveRecommendationEngine(
      mood: getIt<MoodWaveEngine>(),
      track: getIt<TrackWaveEngine>(),
      artist: getIt<ArtistWaveEngine>(),
      continuationConfig: getIt<WaveContinuationConfig>(),
    ),
  );

  // usecases

  getIt.registerFactory(
    () => AddTrackUseCase(
      playlistRepository: getIt(),
      trackResolver: getIt(),
      trackRepository: getIt(),
      ingestionRepository: getIt(),
      contentIdentityService: getIt(),
      analytics: getIt(),
      queueLyrics: getIt(),
      duplicateLookup: getIt(),
    ),
  );

  getIt.registerFactory(
    () => SaveListeningEventUseCase(getIt<ListeningEventRepository>()),
  );
  getIt.registerFactory(
    () => ListeningTracker(saveEvent: getIt<SaveListeningEventUseCase>()),
  );

  getIt.registerLazySingleton<PostDownloadActions>(
    () => PostDownloadActions(
      loadTrack: getIt<TrackRepository>().getTrackById,
      contribute: (track) async {
        await getIt<AudioIngestionService>().onTrackReady(track);
      },
      uploadToLibrary: getIt<LocalLibraryMigration>().uploadDownloaded,
    ),
  );
  getIt.registerFactory(() => AddTrackToPlaylistUseCase(getIt()));
  getIt.registerLazySingleton(
    () => CompleteTrackDownloadUseCase(
      getIt(),
      tracks: getIt(),
      queueLyrics: getIt(),
      onDownloaded: getIt<PostDownloadActions>().run,
      appDir: getIt<String>(),
    ),
  );
  getIt.registerFactory(
    () => RecoverListeningCheckpointUseCase(
      checkpoints: getIt(),
      saveListeningSummary: SaveListeningSummaryUseCase(repo: getIt()),
    ),
  );

  getIt.registerFactory(
    () => RestorePlaybackSessionUseCase(
      sessions: getIt(),
      tracks: getIt(),
      waveScope: getIt<WaveScope>(),
      sharedTracks: (ids) async {
        final saved = await getIt<SharedPlayableSnapshotStore>().loadMany(ids);
        return {
          for (final entry in saved.entries)
            entry.key: entry.value.toTrack().copyWith(id: entry.key),
        };
      },
    ),
  );

  getIt.registerFactory(() => PickLocalTracksUseCase(getIt()));
  getIt.registerFactory(
    () => ImportLocalTracksUseCase((resolved) async {
      final result = await getIt<AddTrackUseCase>().addResolved(resolved);
      if (result.isEmpty) {
        throw result.failures.firstOrNull?.failure ??
            const EmptyResultFailure('import tracks');
      }
    }, contentIdentityService: getIt<TrackContentIdentityService>()),
  );

  getIt.registerFactory(
    () => ScanLocalImportUseCase(
      scanner: getIt(),
      identity: getIt(),
      duplicates: getIt(),
      tracks: getIt(),
    ),
  );
  getIt.registerFactory(
    () => ImportLocalTrackItemUseCase(getIt<AddTrackUseCase>().addResolved),
  );

  // Route-scoped presentation objects. The router owns their lifecycle.
  getIt.registerFactory(
    () => ImportMusicCubit(
      pickLocalTracks: getIt(),
      importLocalTracks: getIt(),
      cloudImport: getIt(),
      identity: getIt(),
    ),
  );
  getIt.registerFactory(
    () => ImportWorkspaceCubit(
      scan: getIt(),
      importItem: getIt(),
      cloudImport: getIt(),
    ),
  );
  getIt.registerFactory(
    () => MusicAnalysisStatusCubit(
      tasks: getIt(),
      emotions: getIt(),
      cloudStatuses: getIt<CloudLocalStore>().watchAnalysisStatuses(),
    ),
  );
  getIt.registerFactory(
    () => MoodMapCubit(repository: getIt(), analytics: getIt()),
  );
  getIt.registerFactory(
    () => TelemetryCubit(
      reporter: getIt(),
      analytics: getIt(),
      consentStore: getIt(),
      initialConsent: getIt(instanceName: 'initialTelemetryConsent'),
      initialAnalyticsConsent: getIt(instanceName: 'initialAnalyticsConsent'),
    ),
  );
  getIt.registerLazySingleton(DeviceStorageModeStore.new);
  getIt.registerFactory(
    () => CloudSessionCubit(
      session: getIt(),
      configured: getIt<OwlSonicApiConfig>().isConfigured,
    ),
  );
  getIt.registerFactory(
    () => CloudStatusCubit(
      configured: getIt<OwlSonicApiConfig>().isConfigured,
      session: getIt(),
      currentSync: () => getIt<CloudSyncCoordinator>().status,
      syncChanges: getIt<CloudSyncCoordinator>().statusChanges,
      pendingUploads: () async =>
          (await getIt<CloudUploadStore>().pending()).length,
      requestSync: () => unawaited(getIt<CloudSyncCoordinator>().requestSync()),
    ),
  );
  getIt.registerFactory(
    () => WaveReadinessCubit(repository: getIt<MoodMapRepository>()),
  );
  getIt.registerFactory(
    () => VerifyEmailCubit(auth: getIt(), analytics: getIt()),
  );
  getIt.registerFactory(() => PasswordResetCubit(auth: getIt()));
  getIt.registerFactory(
    () => CloudAccountCubit(
      session: getIt(),
      configured: getIt<OwlSonicApiConfig>().isConfigured,
      auth: getIt(),
      account: getIt(),
      storageMode: getIt(),
      migration: getIt(),
      sync: getIt(),
      offline: getIt(),
      scope: getIt<AccountScope>(),
      localSyncConsent: getIt<LocalLibrarySyncConsentStore>(),
      playlistSync: getIt<CloudPlaylistSync>(),
      autoSync: getIt<AutoSyncService>(),
    ),
  );
  getIt.registerLazySingleton(
    () => CloudOfflineLibrary(
      store: getIt<CloudLocalStore>(),
      tracks: getIt(),
      mode: getIt<DeviceStorageModeStore>(),
      isEnabled: cloudEnabled,
      playbackUrl: (trackId) async => (await getIt<SignedUrlCache>(
        instanceName: 'cloudPlaybackUrls',
      ).get(trackId)).url,
      artworkUrl: (trackId) async => (await getIt<SignedUrlCache>(
        instanceName: 'cloudArtworkUrls',
      ).get(trackId)).url,
      cache: getIt<CloudAudioCache>(),
      appDir: getIt<String>(),
    ),
  );
  getIt.registerLazySingleton(
    () => DiscoverService(
      remote: getIt(),
      local: getIt(),
      requestSync: () => unawaited(getIt<CloudSyncCoordinator>().requestSync()),
    ),
  );
  getIt.registerLazySingleton(
    () => LocalLibraryMigration(
      tracks: getIt(),
      uploads: getIt(),
      importer: getIt(),
      appDir: getIt<String>(),
    ),
  );
  getIt.registerLazySingleton(
    () => AccountTrackService(
      session: getIt(),
      configured: getIt<OwlSonicApiConfig>().isConfigured,
      tracks: getIt<TrackRepository>(),
      trackResolver: getIt<TrackSourceResolver>(),
      addTrackUseCase: getIt<AddTrackUseCase>(),
      uploader: getIt<CloudTrackUploadRepository>(),
      localStore: getIt<CloudLocalStore>(),
      appDir: getIt<String>(),
      claimer: getIt<CloudProviderClaimRepository>(),
      offlineLibrary: getIt<CloudOfflineLibrary>(),
      migration: getIt<LocalLibraryMigration>(),
      queueLyrics: getIt<QueueLyricsResolutionUseCase>(),
      onLibraryChanged: () =>
          unawaited(getIt<CloudSyncCoordinator>().requestSync()),
    ),
  );
  getIt.registerLazySingleton(
    () => ConnectedAccountsDriftStore(getIt<AppDatabase>()),
  );
  getIt.registerLazySingleton<ConnectedAccountSyncService>(
    () => ConnectedAccountSyncService(
      accountScope: getIt<AccountScope>(),
      prefs: prefs,
      vault: const SecureStorageCredentialVault(),
      driftStore: getIt<ConnectedAccountsDriftStore>(),
      connectors: <ConnectedMusicProvider, ExternalMusicAccountConnector>{
        ConnectedMusicProvider.spotify: SpotifyAccountConnector(),
        ConnectedMusicProvider.yandexMusic: YandexMusicAccountConnector(),
        ConnectedMusicProvider.soundcloud: SoundcloudAccountConnector(
          getClientId: getIt<SoundcloudTrackSource>().getClientId,
          soundcloudSource: getIt<SoundcloudTrackSource>(),
        ),
      },
      trackRepository: getIt<TrackRepository>(),
      trackLocalSource: getIt<TrackLocalDataSource>(),
      playlistRepository: getIt<PlaylistRepository>(),
      searchSource: getIt<SearchSource>(),
      accountTrackService: getIt<AccountTrackService>(),
      cloudLocalStore: getIt<CloudLocalStore>(),
      batchClaimer: getIt<CloudProviderClaimRepository>(),
      playlistSync: getIt<CloudPlaylistSync>(),
      onLibraryMutated: () =>
          unawaited(getIt<CloudSyncCoordinator>().requestSync()),
    ),
    dispose: (service) => service.dispose(),
  );
  unawaited(getIt<ConnectedAccountSyncService>().initialize());
  getIt.registerLazySingleton<OnboardingStore>(
    () => SharedPreferencesOnboardingStore(),
  );
  getIt.registerFactory(() => OnboardingCubit(getIt()));
  getIt.registerFactory(
    () => PlaylistDetailBloc(
      getPlaylistWithTracks: GetPlaylistWithTracksUseCase(
        playlistRepository: getIt(),
        trackRepository: getIt(),
      ),
      updatePlaylist: UpdatePlaylistUseCase(getIt()),
      deletePlaylist: DeletePlaylistUseCase(getIt()),
      addTrack: AddTrackToPlaylistUseCase(getIt()),
      watchPlaylist: WatchPlaylistUseCase(getIt()),
      trackChanges: getIt<TrackRepository>().watchChanges(),
    ),
  );
  getIt.registerFactory(
    () => ArtistDetailBloc(
      watchArtist: WatchArtistUseCase(getIt<ArtistRepository>()),
      getArtistTracks: GetArtistTracksUseCase(getIt<ArtistRepository>()),
    ),
  );

  // One-time upgrade to the v2 multi-source lyrics pipeline: clear cached
  // `notFound` / `ambiguous` states so existing tracks get re-resolved.
  const lyricsV2Key = 'owlsonic.lyrics_pipeline_v2_migrated';
  if (prefs.getBool(lyricsV2Key) != true) {
    unawaited(() async {
      try {
        final db = getIt<AppDatabase>();
        await db.customStatement(
          'DELETE FROM lyrics_resolution_state_table WHERE status IN (?, ?)',
          [Variable.withString('notFound'), Variable.withString('ambiguous')],
        );
        await prefs.setBool(lyricsV2Key, true);
      } catch (_) {}
    }());
  }
}
