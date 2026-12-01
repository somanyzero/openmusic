import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/cloud/account_track_service.dart';
import 'package:owlsonic/core/services/connected_accounts/connected_account_sync_service.dart';
import 'package:owlsonic/core/services/connected_accounts/connectors/soundcloud_account_connector.dart';
import 'package:owlsonic/core/services/connected_accounts/connectors/spotify_account_connector.dart';
import 'package:owlsonic/core/services/connected_accounts/connectors/yandex_music_account_connector.dart';
import 'package:owlsonic/core/services/playback/catalog_query_stream_resolver.dart';
import 'package:owlsonic/core/services/playback/playback_resolver.dart';
import 'package:owlsonic/core/services/track_source_resolver.dart';
import 'package:owlsonic/core/telemetry/analytics_tracker.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/connected_accounts/connected_accounts_drift_store.dart';
import 'package:owlsonic/layers/data/datasources/local/playlist/drift/playlist_drift_local_source.dart';
import 'package:owlsonic/layers/data/datasources/local/track/drift/track_drift_local_source.dart';
import 'package:owlsonic/layers/data/repositories/cloud_local_store.dart';
import 'package:owlsonic/layers/data/repositories/playlist_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/track_repository_impl.dart';
import 'package:owlsonic/layers/domain/entities/artist.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_models.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_upload.dart';
import 'package:owlsonic/layers/domain/entities/connected_accounts/connected_account_models.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_like_level.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/repositories/cloud_repositories.dart';
import 'package:owlsonic/layers/domain/repositories/search_source.dart';
import 'package:owlsonic/layers/domain/repositories/track_content_identity_service.dart';
import 'package:owlsonic/layers/domain/repositories/track_ingestion_repository.dart';
import 'package:owlsonic/layers/domain/usecases/add_track_use_case.dart';
import 'package:owlsonic/layers/presentation/features/settings/ui/connected_accounts/connected_account_auth_sheet.dart';
import 'package:owlsonic/layers/presentation/features/settings/ui/connected_accounts/connected_service_scope_sheet.dart';
import 'package:owlsonic/layers/presentation/features/settings/ui/connected_accounts/connected_services_section.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_owlsonic_backend.dart';
import 'support/ux_harness.dart';

class _InMemoryVault implements ConnectedCredentialVault {
  final _map = <String, StoredServiceCredentials>{};

  @override
  Future<StoredServiceCredentials?> read(
    String ownerKey,
    ConnectedMusicProvider provider,
  ) async => _map['$ownerKey:${provider.apiKey}'];

  @override
  Future<void> write(
    String ownerKey,
    StoredServiceCredentials credentials,
  ) async {
    _map['$ownerKey:${credentials.provider.apiKey}'] = credentials;
  }

  @override
  Future<void> delete(
    String ownerKey,
    ConnectedMusicProvider provider,
  ) async {
    _map.remove('$ownerKey:${provider.apiKey}');
  }
}

class _FakeSpotifyConnector implements ExternalMusicAccountConnector {
  @override
  ConnectedMusicProvider get provider => ConnectedMusicProvider.spotify;

  List<RemoteTrackItem> liked = [
    const RemoteTrackItem(
      remoteId: 'sp_1',
      title: 'Midnight City',
      artists: ['M83'],
      album: 'Hurry Up, We Are Dreaming',
      duration: Duration(seconds: 243),
    ),
    const RemoteTrackItem(
      remoteId: 'sp_2',
      title: 'Starboy',
      artists: ['The Weeknd'],
      album: 'Starboy',
      duration: Duration(seconds: 230),
    ),
  ];

  List<RemoteTrackItem> roadTripTracks = [
    const RemoteTrackItem(
      remoteId: 'sp_2',
      title: 'Starboy',
      artists: ['The Weeknd'],
      album: 'Starboy',
      duration: Duration(seconds: 230),
    ),
    const RemoteTrackItem(
      remoteId: 'sp_3',
      title: 'Nightcall',
      artists: ['Kavinsky'],
      album: 'OutRun',
      duration: Duration(seconds: 258),
    ),
  ];

  static const roadTripSummary = RemotePlaylistSummary(
    id: 'pl_road',
    title: 'Road Trip',
    trackCount: 2,
  );

  @override
  Future<RemoteCatalogOverview> fetchOverview(
    StoredServiceCredentials creds,
  ) async => RemoteCatalogOverview(
    profile: const ConnectedAccountProfile(
      provider: ConnectedMusicProvider.spotify,
      userId: 'user_sp',
      displayName: 'Alex Music',
      handle: '@alex',
    ),
    likedCount: liked.length,
    playlists: const [roadTripSummary],
  );

  @override
  Future<RemoteSelectedCatalog> fetchSelectedCatalog(
    StoredServiceCredentials creds, {
    required ConnectedAccountProfile profile,
    required bool includeLikes,
    required List<RemotePlaylistSummary> playlists,
  }) async => RemoteSelectedCatalog(
    likedTracks: includeLikes ? List.of(liked) : const [],
    playlistTracks: {
      for (final p in playlists)
        if (p.id == roadTripSummary.id)
          p.id: (summary: p, tracks: List.of(roadTripTracks)),
    },
  );
}

class _FakeSearchSource extends SearchSource {
  @override
  Future<List<TrackPreview>> searchExternal(
    String query, {
    int offset = 0,
  }) async => const [];
}

class _FakeBatchClaimer implements CloudProviderClaimRepository {
  final Map<String, CloudLibraryItem> preseededPoolByRef = {};

  @override
  Future<CloudLibraryItem?> claimProviderTrack({
    required String trackId,
    required String provider,
    required String providerTrackId,
    required String title,
    String? artistName,
    String? albumTitle,
    int? year,
  }) async => null;

  @override
  Future<Map<String, CloudLibraryItem>> claimBatch(
    List<ProviderBatchClaimCandidate> items,
  ) async => {
    for (final c in items)
      c.clientRef: ?preseededPoolByRef[c.clientRef],
  };
}

class _NoopUploader implements CloudTrackUploadRepository {
  @override
  Future<CloudTrack> upload(
    CloudUploadRequest request, {
    void Function(int sent, int total)? onProgress,
    Future<void>? cancelled,
  }) => throw UnimplementedError();
}

class _DummyIngestion implements TrackIngestionRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _DummyIdentity implements TrackContentIdentityService {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _NoopAnalytics implements AnalyticsTracker {
  @override
  Future<void> logEvent(String name, {Map<String, Object>? properties}) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  GoogleFonts.config.allowRuntimeFetching = false;
  useTestLocalization();

  group('Connector parsers & PlaybackResolver pending catalog streams', () {
    test(
      'parses Spotify, Yandex Music, and SoundCloud URLs/tracks accurately',
      () {
        final sp = SpotifyAccountConnector.mapSpotifyTrack({
          'id': '4uLU6hMCjMI75M1A2tKUQC',
          'name': 'Never Gonna Give You Up',
          'duration_ms': 213573,
          'artists': [
            {'name': 'Rick Astley'},
          ],
          'album': {
            'name': 'Whenever You Need Somebody',
            'release_date': '1987-11-16',
            'images': [
              {'url': 'https://i.scdn.co/image/cover1'},
            ],
          },
        });
        expect(sp, isNotNull);
        expect(sp!.title, 'Never Gonna Give You Up');
        expect(sp.artists, ['Rick Astley']);
        expect(sp.year, 1987);
        expect(sp.artworkUrl, 'https://i.scdn.co/image/cover1');

        final ym = YandexMusicAccountConnector.mapYandexTrack({
          'id': 38634519,
          'title': 'Звезда по имени Солнце',
          'version': 'Remastered',
          'durationMs': 225000,
          'coverUri': 'avatars.yandex.net/get-music-content/123/%%',
          'artists': [
            {'name': 'Кино'},
          ],
          'albums': [
            {'id': 4973056, 'title': 'Звезда по имени Солнце', 'year': 1989},
          ],
        });
        expect(ym, isNotNull);
        expect(ym!.remoteId, '38634519:4973056');
        expect(ym.title, 'Звезда по имени Солнце (Remastered)');
        expect(
          ym.artworkUrl,
          'https://avatars.yandex.net/get-music-content/123/400x400',
        );

        expect(
          ConnectedAccountAuthSheet.extractYandexTokenFromUrl(
            'https://music.yandex.ru/#access_token=y0_AgAAAA123&token_type=bearer&expires_in=31536000',
          ),
          'y0_AgAAAA123',
        );
        expect(
          SoundcloudAccountConnector.normalizeProfileUrl('@octobersveryown'),
          'https://soundcloud.com/octobersveryown',
        );
        expect(
          SoundcloudAccountConnector.normalizeProfileUrl(
            'https://soundcloud.com/octobersveryown/likes',
          ),
          'https://soundcloud.com/octobersveryown',
        );
      },
    );

    test(
      'PlaybackResolver streams pending catalog tracks while keeping broken local tracks unplayable',
      () {
        const resolver = PlaybackResolver(
          appDir: '/tmp/app',
          cloudEnabled: true,
          sharedEnabled: true,
          pendingCatalogStreamsEnabled: true,
        );

        final encoded = CatalogQueryStreamResolver.encodePayload(
          trackId: '01950000-0000-7000-8000-000000000001',
          query: 'M83 - Midnight City',
          durationMs: 243000,
        );

        final pendingSpotifyTrack = Track(
          id: '01950000-0000-7000-8000-000000000001',
          title: 'Midnight City',
          artists: const [Artist(id: 'a1', name: 'M83')],
          duration: const Duration(seconds: 243),
          source: Source(
            type: SourceType.spotify,
            originalUrl: 'owlsonic-catalog://spotify/sp_1',
            media: MediaLocator(
              type: SourceType.spotify,
              id: encoded,
              url: 'owlsonic-catalog://spotify/sp_1',
            ),
          ),
          addedAt: DateTime.utc(2026, 11, 29),
          filePath: null,
        );

        final res1 = resolver.resolve(pendingSpotifyTrack);
        expect(res1, isA<Resolved>());
        final playable = (res1 as Resolved).playable;
        expect(playable.kind, PlayableKind.providerStream);
        expect(playable.directItem?.provider, 'catalog_query');

        final brokenLocalTrack = Track(
          id: '01950000-0000-7000-8000-000000000002',
          title: 'Broken',
          artists: const [Artist(id: 'a2', name: 'Nobody')],
          duration: const Duration(seconds: 120),
          source: const Source(type: SourceType.localFile, originalUrl: ''),
          addedAt: DateTime.utc(2026, 11, 29),
          filePath: null,
        );
        final res2 = resolver.resolve(brokenLocalTrack);
        expect(res2, isA<Unplayable>());
      },
    );
  });

  group('ConnectedAccountSyncService delta import & UI checkboxes', () {
    test(
      'imports selected likes + playlists, claims shared pool tracks, and skips deleted tracks on delta sync',
      () async {
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final tempDir = Directory.systemTemp.createTempSync('owl_conn_test_');
        final db = AppDatabase(NativeDatabase.memory());
        addTearDown(() async {
          await db.close();
          if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
        });

        final trackLocal = TrackDriftLocalSource(db);
        final trackRepo = TrackRepositoryImpl(localDataSource: trackLocal);
        final playlistLocal = PlaylistDriftLocalSource(db);
        final playlistRepo = PlaylistRepositoryImpl(
          localDataSource: playlistLocal,
        );
        final cloudStore = CloudLocalStore(db);
        final cloud = FakeCloud(initialTokens: tokens());
        await cloud.session.restore();
        final claimer = _FakeBatchClaimer();

        // Preseed `sp_1` in the verified OwlSonic shared pool so it claims with 0 MB!
        claimer.preseededPoolByRef['sp_1'] = CloudLibraryItem(
          id: '01950000-0000-7000-8000-000000000099',
          title: 'Midnight City',
          artistName: 'M83',
          albumTitle: 'Hurry Up, We Are Dreaming',
          albumArtist: null,
          trackNumber: null,
          discNumber: null,
          year: 2011,
          genres: const [],
          duration: const Duration(seconds: 243),
          hasArtwork: false,
          analysisStatus: CloudAnalysisStatus.ready,
          customTitle: null,
          customArtistName: null,
          customAlbumTitle: null,
          addedAt: DateTime.utc(2026, 11, 29),
          updatedAt: DateTime.utc(2026, 11, 29),
          favorite: true,
          customValence: null,
          customArousal: null,
          playCount: 0,
          lastPlayedAt: null,
        );

        final resolver = TrackSourceResolver(const []);
        final accountService = AccountTrackService(
          session: cloud.session,
          configured: true,
          tracks: trackRepo,
          trackResolver: resolver,
          addTrackUseCase: AddTrackUseCase(
            trackResolver: resolver,
            trackRepository: trackRepo,
            playlistRepository: playlistRepo,
            ingestionRepository: _DummyIngestion(),
            contentIdentityService: _DummyIdentity(),
            analytics: _NoopAnalytics(),
          ),
          uploader: _NoopUploader(),
          localStore: cloudStore,
          appDir: tempDir.path,
          claimer: claimer,
        );

        final fakeSpotify = _FakeSpotifyConnector();
        final scope = AccountScope()..change('user_1');
        final syncService = ConnectedAccountSyncService(
          accountScope: scope,
          prefs: prefs,
          vault: _InMemoryVault(),
          driftStore: ConnectedAccountsDriftStore(db),
          connectors: {ConnectedMusicProvider.spotify: fakeSpotify},
          trackRepository: trackRepo,
          trackLocalSource: trackLocal,
          playlistRepository: playlistRepo,
          searchSource: _FakeSearchSource(),
          accountTrackService: accountService,
          cloudLocalStore: cloudStore,
          batchClaimer: claimer,
        );
        addTearDown(syncService.dispose);

        await syncService.setHydrationPaused(true);

        const creds = StoredServiceCredentials(
          provider: ConnectedMusicProvider.spotify,
          secret: 'BQ_test_token',
        );
        final overview = await syncService.previewConnection(creds);
        expect(overview.likedCount, 2);
        expect(overview.playlists.single.title, 'Road Trip');

        final firstOutcome = await syncService.saveConnectionAndSync(
          credentials: creds,
          profile: overview.profile,
          scope: const ConnectedSyncScope(
            syncLikes: true,
            selectedPlaylists: [_FakeSpotifyConnector.roadTripSummary],
            autoSyncEnabled: true,
          ),
        );

        expect(firstOutcome.addedTracks, 3);
        expect(firstOutcome.claimedZeroUpload, 1);
        expect(firstOutcome.queuedForHydration, 2);
        expect(firstOutcome.playlistsUpdated, 1);

        final libraryTracks = await trackRepo.getTracks();
        expect(libraryTracks.length, 3);
        final likedTitles = libraryTracks
            .where((t) => t.likeLevel == TrackLikeLevel.liked)
            .map((t) => t.title)
            .toSet();
        expect(likedTitles, containsAll(['Midnight City', 'Starboy']));

        final summaries = await playlistRepo.watchPlaylistSummaries().first;
        expect(summaries.length, 1);
        expect(summaries.single.name, 'Road Trip');
        expect(summaries.single.trackCount, 2);

        // Delete `Nightcall` (`sp_3`) in OwlSonic and add `Instant Crush` (`sp_4`) in Spotify!
        final nightcall = libraryTracks.firstWhere(
          (t) => t.title == 'Nightcall',
        );
        await (db.delete(
          db.trackTable,
        )..where((t) => t.id.equals(nightcall.id))).go();

        fakeSpotify.liked.add(
          const RemoteTrackItem(
            remoteId: 'sp_4',
            title: 'Instant Crush',
            artists: ['Daft Punk'],
            duration: Duration(seconds: 337),
          ),
        );

        final deltaOutcome = await syncService.syncProvider(
          ConnectedMusicProvider.spotify,
          manual: true,
        );
        expect(deltaOutcome.addedTracks, 1);
        final afterDeltaTitles = (await trackRepo.getTracks())
            .map((t) => t.title)
            .toSet();
        expect(afterDeltaTitles, contains('Instant Crush'));
        expect(afterDeltaTitles, isNot(contains('Nightcall')));
      },
    );

    group('Widget UI', () {
      late Directory tempDir;
      late AppDatabase db;
      late ConnectedAccountSyncService syncService;
      var dbClosed = false;

      setUp(() async {
        dbClosed = false;
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        tempDir = Directory.systemTemp.createTempSync('owl_conn_ui_');
        db = AppDatabase(NativeDatabase.memory());

        final trackLocal = TrackDriftLocalSource(db);
        final trackRepo = TrackRepositoryImpl(localDataSource: trackLocal);
        final playlistRepo = PlaylistRepositoryImpl(
          localDataSource: PlaylistDriftLocalSource(db),
        );
        final cloud = FakeCloud(initialTokens: tokens());
        await cloud.session.restore();

        final resolver = TrackSourceResolver(const []);
        final accountService = AccountTrackService(
          session: cloud.session,
          configured: true,
          tracks: trackRepo,
          trackResolver: resolver,
          addTrackUseCase: AddTrackUseCase(
            trackResolver: resolver,
            trackRepository: trackRepo,
            playlistRepository: playlistRepo,
            ingestionRepository: _DummyIngestion(),
            contentIdentityService: _DummyIdentity(),
            analytics: _NoopAnalytics(),
          ),
          uploader: _NoopUploader(),
          localStore: CloudLocalStore(db),
          appDir: tempDir.path,
        );

        syncService = ConnectedAccountSyncService(
          accountScope: AccountScope()..change('u_ui'),
          prefs: prefs,
          vault: _InMemoryVault(),
          driftStore: ConnectedAccountsDriftStore(db),
          connectors: {ConnectedMusicProvider.spotify: _FakeSpotifyConnector()},
          trackRepository: trackRepo,
          trackLocalSource: trackLocal,
          playlistRepository: playlistRepo,
          searchSource: _FakeSearchSource(),
          accountTrackService: accountService,
          cloudLocalStore: CloudLocalStore(db),
        );
        await syncService.setHydrationPaused(true);
      });

      tearDown(() async {
        syncService.dispose();
        if (!dbClosed) await db.close();
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      testWidgets(
        'renders ConnectedServiceScopeSheet checkboxes and ConnectedServicesView controls',
        timeout: const Timeout(Duration(seconds: 8)),
        (tester) async {
          await pumpApp(
            tester,
            locale: const Locale('ru'),
            theme: ThemeData.dark(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: ConnectedServicesView(
                  service: syncService,
                  authSheetBuilder: (_, _) async =>
                      const StoredServiceCredentials(
                        provider: ConnectedMusicProvider.spotify,
                        secret: 'BQ_ui_token',
                      ),
                ),
              ),
            ),
          );

          expect(
            find.byKey(const ValueKey('connect-btn-spotify')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('connect-btn-yandex_music')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('connect-btn-soundcloud')),
            findsOneWidget,
          );

          await tester.tap(find.byKey(const ValueKey('connect-btn-spotify')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));

          expect(find.byType(ConnectedServiceScopeSheet), findsOneWidget);
          expect(
            find.byKey(const ValueKey('scope-checkbox-likes')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('scope-checkbox-pl-pl_road')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('scope-switch-autosync')),
            findsOneWidget,
          );

          // Close the dialog without kicking off SQLite inside FakeAsync, then
          // execute saveConnectionAndSync inside real async (`runAsync`)!
          await tester.tap(find.byIcon(Icons.close));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          await tester.runAsync(() async {
            final overview = await syncService.previewConnection(
              const StoredServiceCredentials(
                provider: ConnectedMusicProvider.spotify,
                secret: 'BQ_ui_token',
              ),
            );
            await syncService.saveConnectionAndSync(
              credentials: const StoredServiceCredentials(
                provider: ConnectedMusicProvider.spotify,
                secret: 'BQ_ui_token',
              ),
              profile: overview.profile,
              scope: const ConnectedSyncScope(
                syncLikes: true,
                selectedPlaylists: [_FakeSpotifyConnector.roadTripSummary],
                autoSyncEnabled: true,
              ),
            );
          });
          await tester.pump();

          expect(
            find.byKey(const ValueKey('autosync-switch-spotify')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('sync-now-btn-spotify')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('edit-scope-btn-spotify')),
            findsOneWidget,
          );
        },
      );
    });
  });
}
