import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/services/cloud/account_track_service.dart';
import 'package:owlsonic/core/services/playback/search_preview_launcher.dart';
import 'package:owlsonic/core/services/track_source_resolver.dart';
import 'package:owlsonic/core/telemetry/analytics_tracker.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/track/drift/track_drift_local_source.dart';
import 'package:owlsonic/layers/data/repositories/cloud_local_store.dart';
import 'package:owlsonic/layers/data/repositories/track_repository_impl.dart';
import 'package:owlsonic/layers/domain/entities/artist.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_models.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_upload.dart';
import 'package:owlsonic/layers/domain/entities/operation_cancellation.dart';
import 'package:owlsonic/layers/domain/entities/resolved_track_input.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/repositories/cloud_repositories.dart';
import 'package:owlsonic/layers/domain/repositories/playlist_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_content_identity_service.dart';
import 'package:owlsonic/layers/domain/repositories/track_ingestion_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_source.dart';
import 'package:owlsonic/layers/domain/usecases/add_track_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/get_tracks_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/remove_track_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/search_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/update_track_use_case.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/features/track/bloc/track/track_bloc.dart';
import 'package:owlsonic/layers/presentation/shared/playback/preview_quick_actions.dart';
import 'package:path/path.dart' as p;

import 'support/fake_owlsonic_backend.dart';
import 'support/ux_harness.dart';

class _PreviewLauncher implements SearchPreviewLauncher {
  SearchPreviewLaunch answer = const SearchPreviewLaunch(null, null);
  final prepared = <TrackPreview>[];

  @override
  Future<SearchPreviewLaunch> prepare(TrackPreview preview) async {
    prepared.add(preview);
    return answer;
  }

  @override
  void warm(TrackPreview preview) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeClaimer implements CloudProviderClaimRepository {
  CloudLibraryItem? claimAnswer;
  final calls = <String>[];

  @override
  Future<CloudLibraryItem?> claimProviderTrack({
    required String trackId,
    required String provider,
    required String providerTrackId,
    required String title,
    String? artistName,
    String? albumTitle,
    int? year,
  }) async {
    calls.add('$provider:$providerTrackId');
    return claimAnswer;
  }

  @override
  Future<Map<String, CloudLibraryItem>> claimBatch(
    List<ProviderBatchClaimCandidate> items,
  ) async => const {};
}

class _FakeUploader implements CloudTrackUploadRepository {
  final uploadedRequests = <CloudUploadRequest>[];

  @override
  Future<CloudTrack> upload(
    CloudUploadRequest request, {
    void Function(int sent, int total)? onProgress,
    Future<void>? cancelled,
  }) async {
    uploadedRequests.add(request);
    return CloudTrack(
      id: request.trackId,
      title: request.manifest.title,
      artistName: request.manifest.artistName,
      albumTitle: request.manifest.albumTitle,
      duration: const Duration(seconds: 122),
      hasArtwork: false,
      addedAt: DateTime.utc(2026, 11, 29),
    );
  }
}

class _FakeSoundcloudSource extends TrackSource {
  _FakeSoundcloudSource(this.appDir);
  final Directory appDir;
  String? lastStagedPath;

  @override
  SourceType get sourceType => SourceType.soundcloud;

  @override
  bool canHandle(String input) => true;

  @override
  Future<ResolvedTrackInput> resolve(String input) async =>
      throw UnimplementedError();

  @override
  Future<String> download(
    TrackPreview track, {
    OperationCancellation? cancellation,
  }) async {
    final name = 'staged_${track.id}.m4a';
    final file = File(p.join(appDir.path, name));
    file.writeAsBytesSync(const [1, 2, 3, 4]);
    lastStagedPath = file.path;
    return name;
  }
}

class _NoopIngestion implements TrackIngestionRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _NoopPlaylists implements PlaylistRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _NoopIdentity implements TrackContentIdentityService {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _NoopAnalytics implements AnalyticsTracker {
  @override
  Future<void> logEvent(String name, {Map<String, Object>? properties}) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _NoopRemoval extends Fake implements RemoveTrackUseCase {}

class _NoopSearch extends Fake implements SearchUseCase {}

TrackPreview _preview(SourceType source) => TrackPreview(
  id: 'sc-99',
  title: 'Взрослый',
  artist: 'JJ',
  source: source,
  originalUrl: 'https://soundcloud.com/jj/vzroslyy',
  urlFile: '',
  duration: const Duration(seconds: 122),
);

void main() {
  useTestLocalization();

  late FakeCloud cloud;
  late AppDatabase db;
  late Directory tempAppDir;
  late TrackRepositoryImpl trackRepo;
  late CloudLocalStore localStore;
  late _FakeClaimer claimer;
  late _FakeUploader uploader;
  late _FakeSoundcloudSource scSource;
  late _NoopIngestion ingestion;
  late AccountTrackService accountService;
  late TrackBloc trackBloc;
  late _PreviewLauncher previewLauncher;
  late RecordingPlayerBloc player;

  setUp(() async {
    cloud = FakeCloud(initialTokens: tokens());
    await cloud.session.restore();
    db = AppDatabase(NativeDatabase.memory());
    tempAppDir = Directory.systemTemp.createTempSync('owlsonic_pqa_test_');

    trackRepo = TrackRepositoryImpl(localDataSource: TrackDriftLocalSource(db));
    localStore = CloudLocalStore(db);
    claimer = _FakeClaimer();
    uploader = _FakeUploader();
    scSource = _FakeSoundcloudSource(tempAppDir);
    ingestion = _NoopIngestion();
    final resolver = TrackSourceResolver([scSource]);

    final addTrackUseCase = AddTrackUseCase(
      trackResolver: resolver,
      trackRepository: trackRepo,
      ingestionRepository: ingestion,
      playlistRepository: _NoopPlaylists(),
      contentIdentityService: _NoopIdentity(),
      analytics: _NoopAnalytics(),
    );

    accountService = AccountTrackService(
      session: cloud.session,
      configured: true,
      tracks: trackRepo,
      trackResolver: resolver,
      addTrackUseCase: addTrackUseCase,
      uploader: uploader,
      localStore: localStore,
      appDir: tempAppDir.path,
      claimer: claimer,
    );

    trackBloc = TrackBloc(
      trackChangesStream: trackRepo.watchChanges(),
      getTracksUseCase: GetTracksUseCase(trackRepo),
      addTrackUseCase: addTrackUseCase,
      removeTrackUseCase: _NoopRemoval(),
      updateTrackUseCase: UpdateTrackUseCase(trackRepository: trackRepo),
      searchUseCase: _NoopSearch(),
    );

    previewLauncher = _PreviewLauncher();
    player = RecordingPlayerBloc();
    await getIt.reset();
    getIt.registerSingleton<SearchPreviewLauncher>(previewLauncher);
    getIt.registerSingleton<AccountTrackService>(accountService);
  });

  tearDown(() async {
    await trackBloc.close();
    await db.close();
    if (tempAppDir.existsSync()) {
      tempAppDir.deleteSync(recursive: true);
    }
    await getIt.reset();
  });

  List<BlocProvider> providers() => [
    BlocProvider<PlayerBloc>.value(value: player),
    BlocProvider<TrackBloc>.value(value: trackBloc),
  ];

  testWidgets(
    '+ adds cloud-only track with 0 MB left on disk and reactively updates TrackBloc & check icon',
    (tester) async {
      await pumpApp(
        tester,
        home: Scaffold(
          body: PreviewQuickActions(preview: _preview(SourceType.soundcloud)),
        ),
        providers: providers(),
        theme: ThemeData.dark(),
      );

      expect(find.byIcon(Icons.add_circle_outline_rounded), findsOneWidget);
      expect(find.byIcon(Icons.download_outlined), findsOneWidget);

      await tester.runAsync(() async {
        await accountService.addToAccount(_preview(SourceType.soundcloud));
        await Future<void>.delayed(const Duration(milliseconds: 30));
      });
      await tester.pump();

      expect(uploader.uploadedRequests, hasLength(1));
      expect(scSource.lastStagedPath, isNotNull);
      expect(File(scSource.lastStagedPath!).existsSync(), isFalse);

      final tracks = await tester.runAsync(() => trackRepo.getTracks());
      expect(tracks, hasLength(1));
      expect(tracks!.single.title, 'Взрослый');
      expect(tracks.single.isCloudTrack, isTrue);
      expect(tracks.single.filePath, isNull);

      expect(trackBloc.state, isA<TrackLoaded>());
      expect((trackBloc.state as TrackLoaded).tracks, hasLength(1));

      expect(find.byIcon(Icons.check_circle_rounded), findsOneWidget);
      expect(find.byIcon(Icons.download_outlined), findsOneWidget);
    },
  );

  testWidgets(
    '+ uses zero-upload server claim when OwlSonic pool already has verified audio',
    (tester) async {
      claimer.claimAnswer = CloudLibraryItem(
        id: 'claimed-track-id',
        title: 'Взрослый',
        artistName: 'JJ',
        albumTitle: null,
        albumArtist: null,
        trackNumber: null,
        discNumber: null,
        year: 2026,
        genres: const [],
        duration: const Duration(seconds: 122),
        hasArtwork: false,
        analysisStatus: CloudAnalysisStatus.ready,
        customTitle: null,
        customArtistName: null,
        customAlbumTitle: null,
        addedAt: DateTime.utc(2026, 11, 29),
        updatedAt: DateTime.utc(2026, 11, 29),
        favorite: false,
        customValence: null,
        customArousal: null,
        playCount: 0,
        lastPlayedAt: null,
      );

      await pumpApp(
        tester,
        home: Scaffold(
          body: PreviewQuickActions(preview: _preview(SourceType.soundcloud)),
        ),
        providers: providers(),
        theme: ThemeData.dark(),
      );

      await tester.runAsync(() async {
        await accountService.addToAccount(_preview(SourceType.soundcloud));
        await Future<void>.delayed(const Duration(milliseconds: 30));
      });
      await tester.pump();

      expect(claimer.calls, ['soundcloud:sc-99']);
      expect(uploader.uploadedRequests, isEmpty);
      expect(scSource.lastStagedPath, isNull);
      expect(
        (trackBloc.state as TrackLoaded).tracks.single.id,
        'claimed-track-id',
      );
      expect(find.byIcon(Icons.check_circle_rounded), findsOneWidget);
    },
  );

  testWidgets('play with a verified stream queues it unsaved', (tester) async {
    final virtualTrack = Track(
      id: 'owlsonic:shared:soundcloud:sc-99',
      title: 'Взрослый',
      artists: const [Artist(id: 'jj', name: 'JJ')],
      duration: const Duration(seconds: 122),
      source: const Source(
        type: SourceType.soundcloud,
        originalUrl: 'https://soundcloud.com/jj/vzroslyy',
      ),
      addedAt: DateTime(2026),
    );
    previewLauncher.answer = SearchPreviewLaunch(virtualTrack, 'OwlSonic');
    await pumpApp(
      tester,
      home: Scaffold(
        body: PreviewQuickActions(preview: _preview(SourceType.soundcloud)),
      ),
      providers: providers(),
      theme: ThemeData.dark(),
    );

    await tester.tap(find.byKey(const ValueKey('preview-play-sc-99')));
    await flushMicrotasks();
    await tester.pump();
    final queued = player.events.whereType<PlayerQueueSet>().toList();
    expect(queued, hasLength(1));
    expect(queued.single.tracks.single.id, 'owlsonic:shared:soundcloud:sc-99');
  });

  testWidgets('nothing is offered for a local file preview', (tester) async {
    await pumpApp(
      tester,
      home: Scaffold(
        body: PreviewQuickActions(preview: _preview(SourceType.localFile)),
      ),
      providers: providers(),
      theme: ThemeData.dark(),
    );
    expect(find.byType(IconButton), findsNothing);
  });
}
