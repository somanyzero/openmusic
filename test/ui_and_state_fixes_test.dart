import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/network/owlsonic/auth_session.dart';
import 'package:owlsonic/core/network/owlsonic/auth_token_store.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/track/drift/track_drift_local_source.dart';
import 'package:owlsonic/layers/data/models/track_dto.dart';
import 'package:owlsonic/layers/data/repositories/drift_playlist_archive_repository.dart';
import 'package:owlsonic/layers/data/repositories/track_removal_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/track_repository_impl.dart';
import 'package:owlsonic/layers/domain/entities/artist.dart';
import 'package:owlsonic/layers/domain/entities/import_candidate.dart';
import 'package:owlsonic/layers/domain/entities/mood_map.dart';
import 'package:owlsonic/layers/domain/entities/playlist.dart';
import 'package:owlsonic/layers/domain/entities/playlist_smart_cleanup.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/statistic.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_emotion_analysis.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/repositories/local_track_picker.dart';
import 'package:owlsonic/layers/domain/repositories/mood_map_repository.dart';
import 'package:owlsonic/layers/domain/repositories/playlist_repository.dart';
import 'package:owlsonic/layers/domain/services/playlist_smart_cleanup_service.dart';
import 'package:owlsonic/layers/domain/usecases/add_track_to_playlist_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/add_track_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/delete_playlist_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/get_playlist_with_tracks_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/get_statistic_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/import_local_track_item_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/import_local_tracks_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/pick_local_tracks_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/scan_local_import_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/update_playlist_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/watch_playlist_use_case.dart';
import 'package:owlsonic/layers/presentation/features/import_music/bloc/import_music/import_music_cubit.dart';
import 'package:owlsonic/layers/presentation/features/import_music/bloc/import_workspace/import_workspace_cubit.dart';
import 'package:owlsonic/layers/presentation/features/mood_map/bloc/mood_map/mood_map_cubit.dart';
import 'package:owlsonic/layers/presentation/features/onboarding/bloc/onboarding_cubit.dart';
import 'package:owlsonic/layers/presentation/features/onboarding/onboarding_store.dart';
import 'package:owlsonic/layers/presentation/features/playlist/bloc/playlist_detail/playlist_detail_bloc.dart';
import 'package:owlsonic/layers/presentation/features/playlist/ui/playlist_archive_screen.dart';
import 'package:owlsonic/layers/presentation/features/playlist/ui/widgets/playlist_components.dart';
import 'package:owlsonic/layers/presentation/features/statistic/bloc/statistic/statistic_bloc.dart';
import 'package:owlsonic/core/telemetry/analytics_tracker.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/ux_harness.dart';

class _ThrowingTokenStore implements AuthTokenStore {
  AuthTokens? stored;
  bool failWrite = false;
  bool failClear = false;

  @override
  Future<AuthTokens?> read() async => stored;

  @override
  Future<void> write(AuthTokens tokens) async {
    if (failWrite) throw StateError('keychain write failed');
    stored = tokens;
  }

  @override
  Future<void> clear() async {
    if (failClear) throw StateError('keychain clear failed');
    stored = null;
  }
}

class _StubStatisticsUseCase extends Fake implements GetStatisticsUseCase {
  _StubStatisticsUseCase(this._handler);
  final Future<Statistic> Function(StatsPeriod period) _handler;

  @override
  Future<Statistic> execute(StatsPeriod period) => _handler(period);
}

class _ThrowingOnboardingStore implements OnboardingStore {
  @override
  Future<bool> load() async => throw StateError('prefs corrupted');

  @override
  Future<void> save(bool completed) async =>
      throw StateError('prefs write failed');
}

class _StubLocalPicker implements LocalTrackPicker {
  _StubLocalPicker(this.picked);
  final List<TrackPreview> picked;

  @override
  Future<List<TrackPreview>> pickTracks() async => picked;

  @override
  Future<void> clearPickedCache() async {}
}

class _ThrowingScanner extends Fake implements ScanLocalImportUseCase {
  @override
  Future<ImportCandidate> scan(
    String path, {
    Map<String, String> batchIdentities = const {},
  }) async {
    throw const FileSystemException('permission denied', '/music/bad.mp3');
  }
}

class _FailingMoodRepo implements MoodMapRepository {
  _FailingMoodRepo(this.persisted);
  final List<MoodMapTrack> persisted;

  @override
  Future<List<MoodMapTrack>> loadTracks() async => persisted;

  @override
  Future<void> savePersonalPosition(PersonalMoodAdjustment adjustment) async {
    throw StateError('disk full');
  }

  @override
  Future<void> resetPersonalPosition(String trackId) async {}

  @override
  Stream<void> watchChanges() => const Stream.empty();
}

class _SwitchablePlaylistRepo extends Fake implements PlaylistRepository {
  bool shouldFailAdd = false;
  final List<(String, String)> added = [];
  Playlist? currentPlaylist;

  @override
  Future<void> addTrackToPlaylist(String playlistId, String trackId) async {
    if (shouldFailAdd) throw StateError('playlist missing or offline');
    added.add((playlistId, trackId));
  }

  @override
  Future<Playlist?> getPlaylistById(String id) async => currentPlaylist;

  @override
  Stream<Playlist?> watchPlaylistById(String id) =>
      Stream.value(currentPlaylist);

  @override
  Future<void> removeTrackFromPlaylist(
    String playlistId,
    String trackId, {
    int? expectedRevision,
  }) async {}
}

void main() {
  useTestLocalization();

  group('TrackRemovalRepositoryImpl orphan-artist check', () {
    test(
      'removes a track when its artist still has 2+ remaining tracks without throwing StateError',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('owl_rm_');
        addTearDown(() => tempDir.delete(recursive: true));
        final db = AppDatabase(NativeDatabase.memory());
        addTearDown(db.close);
        final source = TrackDriftLocalSource(db);
        final removal = TrackRemovalRepositoryImpl(
          database: db,
          appDir: tempDir.path,
        );

        for (final id in ['t1', 't2', 't3']) {
          await File('${tempDir.path}/$id.mp3').writeAsBytes([1, 2, 3]);
          await source.saveTrack(
            TrackDto(
              id: id,
              title: 'Song $id',
              filePath: '$id.mp3',
              artists: const [
                ArtistDto(id: 'shared-artist', name: 'Shared Artist'),
              ],
              durationMs: 180000,
              sourceType: 'localFile',
              originalUrl: '$id.mp3',
              addedAt: DateTime.utc(2026, 5, 1),
            ),
          );
        }
        await source.saveTrack(
          TrackDto(
            id: 'solo',
            title: 'Solo Song',
            filePath: null,
            artists: const [ArtistDto(id: 'solo-artist', name: 'Solo Artist')],
            durationMs: 120000,
            sourceType: 'owlsonic',
            originalUrl: 'owlsonic://solo',
            addedAt: DateTime.utc(2026, 5, 1),
          ),
        );

        await removal.removeTrack('t1');

        final remainingTracks = await db.select(db.trackTable).get();
        expect(remainingTracks.map((r) => r.id).toSet(), {'t2', 't3', 'solo'});
        expect(File('${tempDir.path}/t1.mp3').existsSync(), isFalse);
        expect(File('${tempDir.path}/t2.mp3').existsSync(), isTrue);

        final artistsAfterFirst = await db.select(db.artistTable).get();
        expect(artistsAfterFirst.map((a) => a.id).toSet(), {
          'shared-artist',
          'solo-artist',
        });

        await removal.removeTrack('solo');
        final artistsAfterSecond = await db.select(db.artistTable).get();
        expect(artistsAfterSecond.map((a) => a.id).toSet(), {'shared-artist'});
      },
    );
  });

  group('AuthSession storage failure resilience', () {
    test(
      'signOut emits signedOut and clears in-memory credentials even when store.clear throws',
      () async {
        final store = _ThrowingTokenStore();
        final session = AuthSession(store: store);
        final tokens = AuthTokens(
          accessToken: 'acc-1',
          refreshToken: 'ref-1',
          accessExpiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
          refreshExpiresAt: DateTime.now().toUtc().add(const Duration(days: 7)),
        );
        await session.signIn(tokens);
        expect(session.isSignedIn, isTrue);

        final events = <AuthStatus>[];
        final sub = session.changes.listen(events.add);
        addTearDown(sub.cancel);

        store.failClear = true;
        await session.signOut();
        await pumpEventQueue();

        expect(session.isSignedIn, isFalse);
        expect(session.status, AuthStatus.signedOut);
        expect(await session.accessToken(), isNull);
        expect(events, [AuthStatus.signedOut]);
      },
    );

    test(
      'signIn rolls back in-memory tokens when store.write throws',
      () async {
        final store = _ThrowingTokenStore()..failWrite = true;
        final session = AuthSession(store: store);
        final tokens = AuthTokens(
          accessToken: 'acc-2',
          refreshToken: 'ref-2',
          accessExpiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
          refreshExpiresAt: DateTime.now().toUtc().add(const Duration(days: 7)),
        );

        await expectLater(session.signIn(tokens), throwsStateError);
        expect(session.isSignedIn, isFalse);
        expect(await session.accessToken(), isNull);
      },
    );
  });

  group('StatisticBloc & StatisticState', () {
    test(
      'distinguishes states by period/values and updates silently on stream pulse without flashing Loading',
      () async {
        expect(
          const StatisticsLoading(StatsPeriod.today),
          isNot(equals(const StatisticsLoading(StatsPeriod.month))),
        );

        var count = 5;
        final pulses = StreamController<void>.broadcast();
        addTearDown(pulses.close);

        final bloc = StatisticBloc(
          getStatistics: _StubStatisticsUseCase(
            (period) async => Statistic(
              totalTracks: count,
              totalTime: Duration(minutes: count * 3),
              uniqueArtists: 2,
              bySource: {SourceType.localFile: count},
              period: period,
            ),
          ),
          statisticChangesStream: pulses.stream,
        );
        addTearDown(bloc.close);

        final emitted = <StatisticState>[];
        final sub = bloc.stream.listen(emitted.add);
        addTearDown(sub.cancel);

        // Initial seed event from watchChanges is skipped by .skip(1)
        pulses.add(null);
        bloc.add(const LoadStatisticEvent(StatsPeriod.twoWeeks));
        await pumpEventQueue();

        expect(emitted, [
          const StatisticsLoading(StatsPeriod.twoWeeks),
          const StatisticsLoaded(
            Statistic(
              totalTracks: 5,
              totalTime: Duration(minutes: 15),
              uniqueArtists: 2,
              bySource: {SourceType.localFile: 5},
              period: StatsPeriod.twoWeeks,
            ),
          ),
        ]);

        // Unchanged background pulse produces zero emissions (Equatable dedupe, no Loading flash).
        emitted.clear();
        pulses.add(null);
        await pumpEventQueue();
        expect(emitted, isEmpty);

        // Changed background pulse emits updated StatisticsLoaded directly without StatisticsLoading!
        count = 6;
        pulses.add(null);
        await pumpEventQueue();
        expect(emitted, [
          const StatisticsLoaded(
            Statistic(
              totalTracks: 6,
              totalTime: Duration(minutes: 18),
              uniqueArtists: 2,
              bySource: {SourceType.localFile: 6},
              period: StatsPeriod.twoWeeks,
            ),
          ),
        ]);
      },
    );

    test(
      'changing period while loading emits new period Loading and ignores stale result',
      () async {
        final slowTwoWeeks = Completer<Statistic>();
        final bloc = StatisticBloc(
          getStatistics: _StubStatisticsUseCase((period) {
            if (period == StatsPeriod.twoWeeks) return slowTwoWeeks.future;
            return Future.value(
              const Statistic(
                totalTracks: 42,
                totalTime: Duration(hours: 2),
                uniqueArtists: 10,
                bySource: {SourceType.owlsonic: 42},
                period: StatsPeriod.month,
              ),
            );
          }),
          statisticChangesStream: const Stream.empty(),
        );
        addTearDown(bloc.close);

        final emitted = <StatisticState>[];
        final sub = bloc.stream.listen(emitted.add);
        addTearDown(sub.cancel);

        bloc.add(const LoadStatisticEvent(StatsPeriod.twoWeeks));
        await pumpEventQueue();
        bloc.add(const ChangePeriodEvent(StatsPeriod.month));
        await pumpEventQueue();

        slowTwoWeeks.complete(Statistic.empty(StatsPeriod.twoWeeks));
        await pumpEventQueue();

        expect(emitted, [
          const StatisticsLoading(StatsPeriod.twoWeeks),
          const StatisticsLoading(StatsPeriod.month),
          const StatisticsLoaded(
            Statistic(
              totalTracks: 42,
              totalTime: Duration(hours: 2),
              uniqueArtists: 10,
              bySource: {SourceType.owlsonic: 42},
              period: StatsPeriod.month,
            ),
          ),
        ]);
      },
    );
  });

  group('Cubit resilience on non-API exceptions', () {
    test('OnboardingCubit becomes ready even when storage throws', () async {
      final cubit = OnboardingCubit(_ThrowingOnboardingStore());
      addTearDown(cubit.close);

      await cubit.initialize();
      expect(
        cubit.state,
        const OnboardingState(isReady: true, isCompleted: false),
      );

      await cubit.completeOnboarding();
      expect(
        cubit.state,
        const OnboardingState(isReady: true, isCompleted: true),
      );
    });

    test(
      'ImportMusicCubit and ImportWorkspaceCubit exit busy state on unexpected exceptions',
      () async {
        const preview = TrackPreview(
          id: 'p1',
          title: 'Song',
          artist: 'Artist',
          duration: Duration(minutes: 3),
          source: SourceType.localFile,
          urlFile: '/tmp/song.mp3',
          originalUrl: '/tmp/song.mp3',
        );
        final importCubit = ImportMusicCubit(
          pickLocalTracks: PickLocalTracksUseCase(_StubLocalPicker([preview])),
          importLocalTracks: ImportLocalTracksUseCase(
            (_) async => throw StateError('db locked'),
          ),
        );
        addTearDown(importCubit.close);

        await importCubit.importLocalTracks([preview]);
        expect(importCubit.state, isA<LocalTracksImported>());
        final imported = importCubit.state as LocalTracksImported;
        expect(imported.result.added, 0);
        expect(imported.result.failed, 1);

        // Subsequent pick is NOT deadlocked.
        await importCubit.pickLocalTracks();
        expect(importCubit.state, isA<LocalTracksPicked>());

        final workspaceCubit = ImportWorkspaceCubit(
          scan: _ThrowingScanner(),
          importItem: ImportLocalTrackItemUseCase(
            (_) async => const AddTrackResult(addedTracks: [], failures: []),
          ),
        );
        addTearDown(workspaceCubit.close);

        await workspaceCubit.addPaths(['/music/bad.mp3']);
        expect(workspaceCubit.state.busy, isFalse);
        expect(workspaceCubit.state.error, isNotNull);
      },
    );

    test(
      'MoodMapCubit reverts dragged track position when savePersonalPosition fails',
      () async {
        final track = Track(
          id: 'm1',
          title: 'Calm Song',
          artists: const [Artist(id: 'a1', name: 'Artist')],
          duration: const Duration(minutes: 3),
          source: const Source(
            type: SourceType.localFile,
            originalUrl: 'm1.mp3',
          ),
          addedAt: DateTime.utc(2026),
        );
        final persistedEntry = MoodMapTrack(
          track: track,
          modelAnalysis: TrackEmotionAnalysis(
            id: 'e1',
            trackId: 'm1',
            representation: 'audio_emotion',
            modelId: 'clap',
            modelVersion: '1',
            preprocessingVersion: 'p',
            contentRevision: 'r',
            audioRevision: 0,
            valence: 0.2,
            arousal: -0.4,
            moodDistribution: null,
            analyzedAt: DateTime.utc(2026),
          ),
        );
        final cubit = MoodMapCubit(
          repository: _FailingMoodRepo([persistedEntry]),
          analytics: const NoopAnalyticsTracker(),
        );
        addTearDown(cubit.close);

        await cubit.initialize();
        cubit.previewPersonalPosition('m1', 0.9, 0.8);
        expect(cubit.state.tracks.single.valence, closeTo(0.9, 1e-6));

        await cubit.savePersonalPosition('m1', 0.9, 0.8);
        expect(cubit.state.error, isNotNull);
        expect(cubit.state.tracks.single.valence, closeTo(0.2, 1e-6));
        expect(cubit.state.tracks.single.arousal, closeTo(-0.4, 1e-6));
      },
    );
  });

  group('DI-wired Smart Cleanup & Archive UI regressions', () {
    test(
      'DI-configured PlaylistSmartCleanupService resolves relative filePath against appDir',
      () async {
        SharedPreferences.setMockInitialValues({});
        final appDir = await Directory.systemTemp.createTemp('owl_di_cleanup_');
        addTearDown(() async {
          await getIt.reset();
          await appDir.delete(recursive: true);
        });
        final db = AppDatabase(NativeDatabase.memory());
        await configureDependencies(appDir: appDir.path, database: db);

        // Relative path that exists inside appDir (NOT process CWD).
        await File('${appDir.path}/present_song.m4a').writeAsBytes([1, 2, 3]);
        final present = Track(
          id: 'ok-1',
          title: 'Present Song',
          artists: const [Artist(id: 'a1', name: 'Artist')],
          duration: const Duration(minutes: 3),
          source: const Source(
            type: SourceType.localFile,
            originalUrl: 'present_song.m4a',
          ),
          addedAt: DateTime.now().toUtc(),
          filePath: 'present_song.m4a',
        );
        final missing = Track(
          id: 'gone-1',
          title: 'Gone Song',
          artists: const [Artist(id: 'a1', name: 'Artist')],
          duration: const Duration(minutes: 3),
          source: const Source(
            type: SourceType.localFile,
            originalUrl: 'missing_song.m4a',
          ),
          addedAt: DateTime.now().toUtc(),
          filePath: 'missing_song.m4a',
        );

        final cleanup = getIt<PlaylistSmartCleanupService>();
        final report = await cleanup.analyze(
          Playlist(
            id: 'pl-rel',
            name: 'Relative Files',
            trackIds: const ['ok-1', 'gone-1'],
            createdAt: DateTime.utc(2026),
          ),
          tracksOverride: [present, missing],
        );

        expect(
          report.broken.map((b) => b.track.id).toList(),
          ['gone-1'],
          reason:
              'Existing relative file inside appDir must NOT be flagged broken',
        );
      },
    );

    testWidgets(
      'PlaylistArchiveScreen keeps archived item when restore fails and switches live on AccountScope change',
      (tester) async {
        final db = AppDatabase(NativeDatabase.memory());
        final scope = AccountScope()..change('acc-a');
        final trackSource = TrackDriftLocalSource(db);
        await trackSource.saveTrack(
          TrackDto(
            id: 'arch-1',
            title: 'Saved In Archive',
            filePath: 'arch-1.mp3',
            artists: const [ArtistDto(id: 'a1', name: 'Artist')],
            durationMs: 180000,
            sourceType: 'localFile',
            originalUrl: 'arch-1.mp3',
            addedAt: DateTime.utc(2026),
          ),
        );
        final archiveRepo = DriftPlaylistArchiveRepository(
          database: db,
          scope: scope,
          tracks: TrackRepositoryImpl(localDataSource: trackSource),
        );
        final playlistRepo = _SwitchablePlaylistRepo()..shouldFailAdd = true;

        await archiveRepo.archiveTrack(
          playlistId: 'pl-deleted',
          playlistName: 'Deleted Playlist',
          trackId: 'arch-1',
          reason: CleanupReason.forgotten,
        );

        await pumpApp(
          tester,
          home: PlaylistArchiveScreen(
            archiveRepository: archiveRepo,
            playlistRepository: playlistRepo,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Saved In Archive'), findsOneWidget);

        // Failed restore MUST NOT delete the track from Archive!
        await tester.tap(find.text('Restore'));
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
        expect(await archiveRepo.getArchivedTracks(), hasLength(1));
        expect(find.text('Saved In Archive'), findsOneWidget);

        // Switching AccountScope dynamically hides acc-a's archive on the open screen.
        scope.change('acc-b');
        await tester.pumpAndSettle();
        expect(find.text('Saved In Archive'), findsNothing);

        // Switching back to acc-a shows it again, and a succeeding restore removes it.
        scope.change('acc-a');
        await tester.pumpAndSettle();
        expect(find.text('Saved In Archive'), findsOneWidget);

        playlistRepo.shouldFailAdd = false;
        await tester.tap(find.text('Restore'));
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
        expect(playlistRepo.added, [('pl-deleted', 'arch-1')]);
        expect(await archiveRepo.getArchivedTracks(), isEmpty);

        // Unmount StreamBuilder so Drift's StreamQueryStore zero-duration cleanup
        // timer fires inside FakeAsync before closing the database.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
        await db.close();
      },
    );

    testWidgets(
      'PlaylistDetailBloc removes only the selected duplicate occurrence without duplicate-key crashes',
      (tester) async {
        final dupTrack = Track(
          id: 'dup-1',
          title: 'Repeated Track',
          artists: const [Artist(id: 'a1', name: 'Artist')],
          duration: const Duration(minutes: 3),
          source: const Source(
            type: SourceType.localFile,
            originalUrl: 'dup.mp3',
          ),
          addedAt: DateTime.utc(2026),
          filePath: 'dup.mp3',
        );
        final otherTrack = Track(
          id: 'other-2',
          title: 'Second Track',
          artists: const [Artist(id: 'a1', name: 'Artist')],
          duration: const Duration(minutes: 3),
          source: const Source(
            type: SourceType.localFile,
            originalUrl: 'other.mp3',
          ),
          addedAt: DateTime.utc(2026),
          filePath: 'other.mp3',
        );
        final playlist = Playlist(
          id: 'pl-dup',
          name: 'Dupes',
          trackIds: const ['dup-1', 'other-2', 'dup-1'],
          createdAt: DateTime.utc(2026),
        );
        final playlistRepo = _SwitchablePlaylistRepo()
          ..currentPlaylist = playlist;
        final trackRepo = _FixedTrackRepo([dupTrack, otherTrack]);

        final bloc = PlaylistDetailBloc(
          getPlaylistWithTracks: GetPlaylistWithTracksUseCase(
            playlistRepository: playlistRepo,
            trackRepository: trackRepo,
          ),
          updatePlaylist: UpdatePlaylistUseCase(playlistRepo),
          deletePlaylist: DeletePlaylistUseCase(playlistRepo),
          addTrack: AddTrackToPlaylistUseCase(playlistRepo),
          watchPlaylist: WatchPlaylistUseCase(playlistRepo),
          trackChanges: const Stream.empty(),
        )..add(const PlaylistDetailLoad('pl-dup'));
        addTearDown(bloc.close);

        await pumpApp(
          tester,
          providers: [BlocProvider<PlaylistDetailBloc>.value(value: bloc)],
          home: Scaffold(
            body: BlocBuilder<PlaylistDetailBloc, PlaylistDetailState>(
              builder: (context, state) {
                if (state is! PlaylistDetailLoaded) {
                  return const CircularProgressIndicator();
                }
                final tracks = state.tracks;
                final seen = <String, int>{};
                final keys = <String>[
                  for (final t in tracks)
                    '${t.id}#${seen[t.id] = (seen[t.id] ?? 0) + 1}',
                ];
                return ReorderableListView.builder(
                  itemCount: tracks.length,
                  onReorderItem: (oldIndex, newIndex) {},
                  itemBuilder: (context, index) => PlaylistEditableTrackItem(
                    key: ValueKey(keys[index]),
                    track: tracks[index],
                    onRemove: () => context.read<PlaylistDetailBloc>().add(
                      PlaylistDetailRemoveTrack(tracks[index].id, index: index),
                    ),
                  ),
                );
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Repeated Track'), findsNWidgets(2));
        bloc.add(const PlaylistDetailRemoveTrack('dup-1', index: 2));
        await tester.pumpAndSettle();

        final loaded = bloc.state as PlaylistDetailLoaded;
        expect(loaded.tracks.map((t) => t.id).toList(), ['dup-1', 'other-2']);
      },
    );
  });

  group('Codebase translation literal verification', () {
    test(
      'every literal .tr("key") call in lib/ resolves to a leaf string in en.json and ru.json',
      () {
        Map<String, dynamic> loadLocale(String code) =>
            jsonDecode(
                  File('assets/translations/$code.json').readAsStringSync(),
                )
                as Map<String, dynamic>;

        Object? lookup(Map<String, dynamic> root, String dottedKey) {
          Object? current = root;
          for (final segment in dottedKey.split('.')) {
            if (current is Map<String, dynamic> &&
                current.containsKey(segment)) {
              current = current[segment];
            } else {
              return null;
            }
          }
          return current;
        }

        final en = loadLocale('en');
        final ru = loadLocale('ru');
        final pattern = RegExp(
          r'''(?:\bcontext\.tr|\btr)\(\s*['"]([a-zA-Z0-9_]+(?:\.[a-zA-Z0-9_]+)+)['"]''',
        );
        final missing = <String>[];

        for (final entity in Directory('lib').listSync(recursive: true)) {
          if (entity is! File || !entity.path.endsWith('.dart')) continue;
          final source = entity.readAsStringSync();
          for (final match in pattern.allMatches(source)) {
            final key = match.group(1)!;
            final enVal = lookup(en, key);
            final ruVal = lookup(ru, key);
            if (enVal is! String) {
              missing.add(
                '${entity.path}: "$key" missing/non-string in en.json',
              );
            }
            if (ruVal is! String) {
              missing.add(
                '${entity.path}: "$key" missing/non-string in ru.json',
              );
            }
          }
        }

        expect(missing, isEmpty, reason: missing.join('\n'));
      },
    );
  });
}

class _FixedTrackRepo extends Fake implements TrackRepositoryImpl {
  _FixedTrackRepo(this._tracks);
  final List<Track> _tracks;

  @override
  Future<List<Track>> getTracksByIds(List<String> ids) async {
    final byId = {for (final t in _tracks) t.id: t};
    return [for (final id in ids) ?byId[id]];
  }
}
