import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/audio_player/playback_command_bus_impl.dart';
import 'package:owlsonic/core/services/music_analysis/music_analysis_model_registry.dart';
import 'package:owlsonic/core/services/recommendation/mood_wave_config.dart';
import 'package:owlsonic/core/services/recommendation/mood_wave_engine.dart';
import 'package:owlsonic/core/telemetry/analytics_tracker.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/repositories/cloud_local_store.dart';
import 'package:owlsonic/layers/data/repositories/playback_session_repository_impl.dart';
import 'package:owlsonic/core/network/owlsonic/auth_session.dart';
import 'package:owlsonic/core/services/cloud/cloud_sync_coordinator.dart';
import 'package:owlsonic/core/services/cloud/sync_engine.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_models.dart';
import 'package:owlsonic/layers/domain/repositories/cloud_repositories.dart';
import 'package:owlsonic/layers/domain/services/wave_scope.dart';

import 'package:owlsonic/layers/domain/entities/artist.dart';
import 'package:owlsonic/layers/domain/entities/listening_summary.dart';
import 'package:owlsonic/layers/domain/entities/mood_map.dart';
import 'package:owlsonic/layers/domain/entities/mood_wave.dart';
import 'package:owlsonic/layers/domain/entities/music_analysis.dart';
import 'package:owlsonic/layers/domain/entities/playback_session.dart';
import 'package:owlsonic/layers/domain/entities/queue_entry_provenance.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_embedding.dart';
import 'package:owlsonic/layers/domain/entities/track_emotion_analysis.dart';
import 'package:owlsonic/layers/domain/entities/track_temporal_embedding.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';
import 'package:owlsonic/layers/domain/repositories/listening_checkpoint_repository.dart';
import 'package:owlsonic/layers/domain/repositories/listening_summary_repository.dart';
import 'package:owlsonic/layers/domain/repositories/mood_map_repository.dart';
import 'package:owlsonic/layers/domain/repositories/playback_session_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_embedding_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_temporal_embedding_repository.dart';
import 'package:owlsonic/layers/domain/services/listening_tracker.dart';
import 'package:owlsonic/layers/domain/usecases/build_playback_queue_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/restore_playback_session_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/save_listening_summary_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/skip_track_use_case.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';

import 'owlsonic_sync_apply_test.dart' as sync;
import 'support/fake_owlsonic_backend.dart';

/// A Wave belongs to the account context it was made in. When that context
/// ends, nothing that was started under it - in memory or on disk, already
/// running or still queued - may bring the Wave back or touch the next one.
void main() {
  late _World world;

  setUp(() async => world = await _World.create());
  tearDown(() => world.dispose());

  /// What sign-out does on this device, in the order it does it.
  Future<void> signOut() async {
    world.store.invalidateWaveContext();
    await world.store.purgeCloudData();
  }

  Future<_Run> waveRun() async {
    final run = await world.boot();
    run.start();
    await _until(run.bloc, (s) => s.queue.length == 5 && s.isReady);
    await world.sessions.written(5);
    return run;
  }

  group('A: sign-out then save', () {
    test('saving the remaining queue does not recreate the Wave', () async {
      final run = await waveRun();
      final slots = run.bloc.state.queueItemIds;
      expect(await world.waveRows(), hasLength(1));

      await signOut();
      run.bloc.add(PlayerTracksAppended([_track('manual-a')]));
      await _until(run.bloc, (s) => s.queue.length == 6);
      await world.shutdown(run);

      expect(await world.waveRows(), isEmpty);
      final saved = (await world.sessions.load())!;
      expect(saved.waveSession, isNull);
      expect(saved.queueItemIds!.take(5), slots, reason: 'slot ids are stable');
      expect(
        saved.queueProvenance,
        everyElement(const QueueEntryProvenance.manual()),
      );
    });

    test('the player drops the Wave but keeps the queue and slot', () async {
      final run = await waveRun();
      final before = run.bloc.state;

      await signOut();
      await _until(run.bloc, (s) => s.waveSession == null);

      final after = run.bloc.state;
      expect(after.waveContinuationStatus, WaveContinuationStatus.inactive);
      expect(after.queue, before.queue);
      expect(after.queueItemIds, before.queueItemIds);
      expect(after.currentQueueItemId, before.currentQueueItemId);
      expect(
        after.queueProvenance,
        everyElement(const QueueEntryProvenance.manual()),
      );
    });

    test(
      'a write built from the stale state is stripped, not applied',
      () async {
        await waveRun();
        final stale = (await world.sessions.load())!.copyWith(
          waveScopeGeneration: 0,
        );
        expect(stale.waveSession!.id, 'wave-1');
        await signOut();

        await world.sessions.replace(stale);
        await world.sessions.updatePlayback(stale);

        expect(await world.waveRows(), isEmpty);
        final saved = (await world.sessions.load())!;
        expect(saved.waveSession, isNull);
        expect(saved.queueTrackIds, hasLength(5), reason: 'the queue is kept');
        expect(
          saved.queueProvenance,
          everyElement(const QueueEntryProvenance.manual()),
        );
      },
    );

    test('a stale write cannot end the Wave of the next context', () async {
      final run = await waveRun();
      final stale = (await world.sessions.load())!.copyWith(
        waveScopeGeneration: 0,
      );
      await signOut();
      await _until(run.bloc, (s) => s.waveSession == null);
      run.start(valence: 0.05);
      await _until(run.bloc, (s) => s.waveSession?.id == 'wave-2' && s.isReady);
      await world.sessions.written(
        5,
        where: (s) => s.waveSession?.id == 'wave-2',
      );

      await world.sessions.updatePlayback(stale);
      await world.sessions.replace(stale);

      expect((await world.sessions.load())!.waveSession!.id, 'wave-2');
      expect((await world.waveRows()).single.state, 'active');
    });
  });

  group('B: another account restores', () {
    test('B cannot restore the Wave of A after the purge', () async {
      final run = await waveRun();
      await world.shutdown(run);
      await signOut();

      final b = await world.boot();

      expect(b.bloc.state.waveSession, isNull);
      expect(
        b.bloc.state.queueProvenance,
        everyElement(const QueueEntryProvenance.manual()),
      );
      expect(b.moods.loadCalls, 0);
    });

    test(
      'a restore that read the Wave before the switch does not keep it',
      () async {
        final run = await waveRun();
        await world.shutdown(run);
        world.sessions.loadGate = Completer<void>();

        final b = await world.boot(awaitRestore: false);
        await world.sessions.loaded();
        world.store.invalidateWaveContext();
        world.sessions.loadGate!.complete();
        await _until(b.bloc, (s) => !s.isRestoring);

        expect(b.bloc.state.waveSession, isNull);
        expect(
          b.bloc.state.queue,
          hasLength(5),
          reason: 'the queue itself stays',
        );
        expect(
          b.bloc.state.queueProvenance,
          everyElement(const QueueEntryProvenance.manual()),
        );
        await world.shutdown(b);
        expect(
          (await world.sessions.load())!.waveSession,
          isNull,
          reason: 'not re-saved by the restore',
        );
      },
    );
  });

  group('C: generation in flight', () {
    test('a Wave computed for A does not touch the queue of B', () async {
      final held =
          _MoodMapMemory(List.generate(12, (i) => _moodTrack('track-$i', i)))
            ..holdCall = 1
            ..hold = Completer<void>();
      final run = await world.boot(moodMap: held);
      run.bloc.add(PlayerQueueSet([_track('manual-a')], autoPlay: false));
      await _until(run.bloc, (s) => s.queue.length == 1);
      final before = run.bloc.state.queueItemIds;

      run.start();
      await _until(run.bloc, (s) => s.isWaveGenerating);
      await world.store.purgeCloudData();
      world.store.invalidateWaveContext();
      held.hold!.complete();
      await _until(
        run.bloc,
        (s) => s.waveSession == null && !s.isWaveGenerating,
      );

      expect(run.bloc.state.queue.map((t) => t.id), ['manual-a']);
      expect(run.bloc.state.queueItemIds, before);
      expect(run.player.queue.map((t) => t.id), ['manual-a']);
      expect(run.player.appendCalls, 0);
      expect(held.loadCalls, 1);
      await world.shutdown(run);
      expect(await world.waveRows(), isEmpty);
    });

    test(
      'a continuation computed for A appends nothing after the switch',
      () async {
        final held = _MoodMapMemory(
          List.generate(12, (i) => _moodTrack('track-$i', i)),
        )..holdCall = 2;
        final run = await world.boot(moodMap: held);
        run.start();
        await _until(run.bloc, (s) => s.queue.length == 5 && s.isReady);
        held.hold = Completer<void>();

        run.player.index.add(1);
        await _until(run.bloc, (s) => s.isWaveGenerating);
        await signOut();
        held.hold!.complete();
        await _until(
          run.bloc,
          (s) => s.waveSession == null && !s.isWaveGenerating,
        );

        expect(run.bloc.state.queue, hasLength(5));
        expect(run.player.appendCalls, 0);
        expect(await world.waveRows(), isEmpty);
      },
    );

    test(
      'a recommendation held across A to B leaves the queue and Wave of B',
      () async {
        final held =
            _MoodMapMemory(List.generate(12, (i) => _moodTrack('track-$i', i)))
              ..holdCall = 1
              ..hold = Completer<void>();
        final run = await world.boot(moodMap: held);
        run.bloc.add(PlayerQueueSet([_track('manual-a')], autoPlay: false));
        await _until(run.bloc, (s) => s.queue.length == 1);
        final before = run.bloc.state.queueItemIds;

        run.start();
        await _until(run.bloc, (s) => s.isWaveGenerating);
        world.store.switchWaveOwner(WaveOwner.account('user-b'));
        held.hold!.complete();
        await _until(
          run.bloc,
          (s) => s.waveSession == null && !s.isWaveGenerating,
        );

        expect(run.bloc.state.queue.map((t) => t.id), ['manual-a']);
        expect(run.bloc.state.queueItemIds, before);
        expect(run.player.appendCalls, 0);
        expect(await world.waveRows(), isEmpty);

        // B's own Wave is owned by B, and survives a restart as B's.
        run.start(valence: 0.05);
        await _until(run.bloc, (s) => s.waveSession != null && s.isReady);
        await world.sessions.written(
          5,
          where: (s) => s.waveSession?.id == 'wave-2',
        );
        expect((await world.waveRows()).single.ownerKey, 'account:user-b');
        await world.shutdown(run);
        final restart = await world.boot();
        expect(restart.bloc.state.waveSession?.id, 'wave-2');
      },
    );

    test('the visible Wave is cleared when the owner changes', () async {
      final run = await waveRun();
      final slots = run.bloc.state.queueItemIds;

      world.store.switchWaveOwner(WaveOwner.account('user-b'));
      await _until(run.bloc, (s) => s.waveSession == null);

      expect(run.bloc.state.queueItemIds, slots);
      expect(
        run.bloc.state.queueProvenance,
        everyElement(const QueueEntryProvenance.manual()),
      );
      await world.shutdown(run);
      final restart = await world.boot();
      expect(restart.bloc.state.waveSession, isNull);
    });

    test('B can start its own Wave right after', () async {
      final run = await waveRun();
      await signOut();
      await _until(run.bloc, (s) => s.waveSession == null);

      run.start(valence: 0.05);
      await _until(run.bloc, (s) => s.waveSession?.id == 'wave-2' && s.isReady);

      expect(
        run.bloc.state.queueProvenance,
        everyElement(const QueueEntryProvenance.wave('wave-2')),
      );
    });
  });

  group('D: delayed persistence', () {
    test('a write held back across the switch keeps the queue only', () async {
      world.sessions.writeGate = Completer<void>();
      final run = await world.boot();
      run.start();
      await _until(run.bloc, (s) => s.queue.length == 5 && s.isReady);
      expect(await world.sessions.load(), isNull, reason: 'nothing stored yet');

      await signOut();
      world.sessions.writeGate!.complete();
      await _until(run.bloc, (s) => s.waveSession == null);
      await world.shutdown(run);

      expect(await world.waveRows(), isEmpty);
      final saved = (await world.sessions.load())!;
      expect(saved.waveSession, isNull);
      expect(saved.queueTrackIds, hasLength(5));
      expect(
        saved.queueProvenance,
        everyElement(const QueueEntryProvenance.manual()),
      );
    });

    test('a write that is ahead of the purge is removed by it', () async {
      final run = await waveRun();
      await world.shutdown(run);
      final stale = (await world.sessions.load())!.copyWith(
        waveScopeGeneration: 0,
      );

      final write = world.sessions.replace(stale);
      final purge = signOut();
      await Future.wait([write, purge]);

      expect(await world.waveRows(), isEmpty);
    });
  });

  group('E and F: repeated switches', () {
    test('signing out twice is harmless', () async {
      final run = await waveRun();
      final slots = run.bloc.state.queueItemIds;

      await signOut();
      await signOut();
      await _until(run.bloc, (s) => s.waveSession == null);
      await signOut();

      expect(run.bloc.state.queueItemIds, slots);
      expect(await world.waveRows(), isEmpty);
      await world.shutdown(run);
      final again = await world.boot();
      expect(again.bloc.state.queueItemIds, slots);
      expect(again.bloc.state.waveSession, isNull);
    });

    test('A to B to A never carries a Wave across', () async {
      final run = await world.boot();
      run.start();
      await _until(run.bloc, (s) => s.waveSession?.id == 'wave-1' && s.isReady);
      await world.sessions.written(5);
      await signOut();
      await _until(run.bloc, (s) => s.waveSession == null);
      expect(await world.waveRows(), isEmpty);

      run.start(valence: 0.05);
      await _until(run.bloc, (s) => s.waveSession?.id == 'wave-2' && s.isReady);
      await world.sessions.written(
        5,
        where: (s) => s.waveSession?.id == 'wave-2',
      );
      expect((await world.waveRows()).map((r) => r.id), ['wave-2']);
      await signOut();
      await _until(run.bloc, (s) => s.waveSession == null);
      expect(await world.waveRows(), isEmpty);

      await world.shutdown(run);
      final a = await world.boot();
      expect(a.bloc.state.waveSession, isNull);
      expect(
        a.bloc.state.queueProvenance,
        everyElement(const QueueEntryProvenance.manual()),
      );
    });
  });

  group('G: offline and local use', () {
    test(
      'a Wave that was never signed out resumes without any request',
      () async {
        final run = await waveRun();
        await world.shutdown(run);

        final restart = await world.boot();

        expect(restart.bloc.state.waveSession!.id, 'wave-1');
        expect(restart.moods.loadCalls, 0);
        expect(restart.player.appendCalls, 0);
      },
    );

    test('restoring twice after a switch gives the same state', () async {
      final run = await waveRun();
      await world.shutdown(run);
      await signOut();

      final restore = world.restoreUseCase();
      final first = await restore();
      final second = await restore();

      expect(second, first);
      expect(first!.waveSession, isNull);
      expect(await world.waveRows(), isEmpty);
    });
  });

  group('H: the real sign-out path', () {
    late Directory dir;
    late AuthSession session;
    late _Owner owner;
    late List<String> cleanups;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('owl-wave-iso');
      session = AuthSession(
        store: MemoryTokenStore()..tokens = tokens(),
        now: () => fakeNow,
      );
      await session.restore();
      // The account `/v1/me` confirmed before the app was last closed.
      owner = _Owner()..value = 'user-a';
      await world.store.verifyWaveOwner('user-a', mark: session.fingerprint);
      cleanups = [];
    });
    tearDown(() => dir.delete(recursive: true));

    CloudSyncCoordinator coordinator(CloudLocalStore local) {
      final instance = CloudSyncCoordinator(
        session: session,
        configured: true,
        account: _FixedAccount('user-a'),
        remote: _Remote(sync.page(const [])),
        local: local,
        owner: owner,
        cursorsFor: (_) => _Cursors(),
        afterPurge: [() async => cleanups.add('purged')],
      );
      addTearDown(instance.dispose);
      return instance;
    }

    test('signing out drops the Wave and keeps local audio', () async {
      final file = File('${dir.path}/mine.mp3')..writeAsStringSync('audio');
      await world.database
          .into(world.database.trackTable)
          .insert(
            TrackTableCompanion.insert(
              id: 'cloud-with-my-file',
              title: 'mine',
              sourceType: SourceType.owlsonic.name,
              sourceUri: file.path,
              pathToFile: Value(file.path),
            ),
          );
      final run = await waveRun();
      await coordinator(world.store).start();
      await pumpEventQueue();

      await session.signOut();
      await _until(run.bloc, (s) => s.waveSession == null);
      await pumpEventQueue();

      expect(file.existsSync(), isTrue);
      expect(await world.waveRows(), isEmpty);
      expect(cleanups, ['purged'], reason: 'cloud cleanup still runs once');
      expect(owner.value, isNull);
      final kept = await (world.database.select(
        world.database.trackTable,
      )..where((t) => t.id.equals('cloud-with-my-file'))).getSingle();
      expect(kept.sourceType, SourceType.localFile.name);
      expect(kept.pathToFile, file.path);
    });

    test('a failing purge still ends the Wave context', () async {
      final run = await waveRun();
      await coordinator(
        _FailingPurgeStore(world.database, world.scope),
      ).start();
      await pumpEventQueue();

      await session.signOut();
      await _until(run.bloc, (s) => s.waveSession == null);

      expect(run.bloc.state.queue, hasLength(5));
    });

    test(
      'signing in as another account without a sign-out ends it too',
      () async {
        final run = await waveRun();
        await coordinator(world.store).start();
        await pumpEventQueue();
        expect(run.bloc.state.waveSession, isNotNull);

        await session.signIn(tokens(access: 'access-B', refresh: 'refresh-B'));
        await _until(run.bloc, (s) => s.waveSession == null);
      },
    );

    test('a token refresh of the same session keeps the Wave', () async {
      final run = await waveRun();
      final instance = coordinator(world.store);
      await instance.start();
      await pumpEventQueue();

      instance.setForeground(true);
      await pumpEventQueue();

      expect(run.bloc.state.waveSession!.id, 'wave-1');
    });
  });

  group('I to L: slots, provenance and atomicity', () {
    test('manual entries never become Wave entries', () async {
      final run = await waveRun();
      run.bloc.add(PlayerTracksAppended([_track('manual-a')]));
      await _until(run.bloc, (s) => s.queue.length == 6);
      await signOut();
      await _until(run.bloc, (s) => s.waveSession == null);
      run.bloc.add(PlayerTracksAppended([_track('manual-a')]));
      await _until(run.bloc, (s) => s.queue.length == 7);
      await world.shutdown(run);

      final saved = (await world.sessions.load())!;
      expect(
        saved.queueProvenance!.where((p) => p.origin == QueueEntryOrigin.wave),
        isEmpty,
      );
      expect(saved.queueItemIds!.toSet(), hasLength(7));
    });

    test('a failed stale write changes nothing', () async {
      final run = await waveRun();
      await world.shutdown(run);
      final before = await world.snapshotRows();
      final broken = PlaybackSession(
        queueTrackIds: const ['track-1', 'no-such-track'],
        queueItemIds: const ['x1', 'x2'],
        currentTrackId: 'track-1',
        currentQueueItemId: 'x1',
        currentQueuePosition: 0,
        position: Duration.zero,
        shuffleEnabled: false,
        loopMode: PlaybackLoopMode.off,
        updatedAt: DateTime.utc(2026),
        waveScopeGeneration: 0,
      );
      await signOut();
      final purged = await world.snapshotRows();

      await expectLater(world.sessions.replace(broken), throwsA(anything));

      expect(await world.snapshotRows(), purged);
      expect(before, isNot(purged), reason: 'the purge did remove the Wave');
    });
  });
}

class _FailingPurgeStore extends CloudLocalStore {
  _FailingPurgeStore(super.db, WaveScope scope) : super(waveScope: scope);
  @override
  Future<void> purgeCloudData() async => throw StateError('disk I/O error');
}

class _Owner implements CloudAccountOwnerStore {
  String? value;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String? accountId) async => value = accountId;
}

class _Cursors implements SyncCursorStore {
  String? value;
  @override
  Future<void> clear() async => value = null;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String cursor) async => value = cursor;
}

class _FixedAccount extends Fake implements CloudAccountRepository {
  _FixedAccount(this.id);
  final String id;
  @override
  Future<CloudUser> me() async =>
      CloudUser(id: id, email: '$id@example.com', createdAt: fakeNow);
}

class _Remote implements CloudSyncRepository {
  _Remote(this.page);
  final SyncPage page;
  @override
  Future<SyncPage> pull({String? cursor, int? limit}) async => page;
}

extension on PlayerState {
  bool get isReady =>
      waveSession != null &&
      waveContinuationStatus == WaveContinuationStatus.ready;
}

Future<void> _until(
  PlayerBloc bloc,
  bool Function(PlayerState state) condition,
) async {
  if (condition(bloc.state)) return;
  await bloc.stream.firstWhere(condition).timeout(const Duration(seconds: 5));
}

class _Run {
  _Run({required this.bloc, required this.player, required this.moods});

  final PlayerBloc bloc;
  final _FakeAudioPlayer player;
  final _MoodMapMemory moods;

  void start({double valence = 0, double radius = 0.5}) => bloc.add(
    PlayerMoodWaveStarted(
      targetValence: valence,
      targetArousal: 0,
      radius: radius,
      mode: MoodWaveMode.stay,
      autoPlay: false,
    ),
  );
}

/// One database that outlives several blocs, which is what a restart is.
class _World {
  _World._(this.database, this.scope)
    : sessions = _RecordingSessions(database, scope);

  final AppDatabase database;
  final WaveScope scope;
  final _RecordingSessions sessions;

  /// The cloud store of this device: signing out purges through it.
  CloudLocalStore get store => CloudLocalStore(database, waveScope: scope);
  final _runs = <_Run>[];
  var _slots = 0;
  var _waves = 0;

  static Future<_World> create() async {
    final database = AppDatabase(NativeDatabase.memory());
    for (final id in [
      for (var i = 0; i < 12; i++) 'track-$i',
      'manual-a',
      'unplayable',
    ]) {
      await database
          .into(database.trackTable)
          .insert(
            TrackTableCompanion.insert(
              id: id,
              title: id,
              sourceType: 'localFile',
              sourceUri: '/$id.mp3',
              pathToFile: Value(id == 'unplayable' ? null : '$id.mp3'),
            ),
          );
    }
    return _World._(database, WaveScope());
  }

  Future<_Run> boot({
    int trackCount = 12,
    bool deterministicWaveIds = true,
    bool awaitRestore = true,
    _MoodMapMemory? moodMap,
  }) async {
    final player = _FakeAudioPlayer();
    final moods =
        moodMap ??
        _MoodMapMemory(
          List.generate(
            trackCount,
            (index) => _moodTrack('track-$index', index),
          ),
        );
    final engine = MoodWaveEngine(
      moods: moods,
      globalEmbeddings: _EmptyGlobalEmbeddings(),
      temporalEmbeddings: _EmptyTemporalEmbeddings(),
      registry: MusicAnalysisModelRegistry(
        models: const MusicAnalysisModels(schemaVersion: '1', models: []),
      ),
      config: const MoodWaveConfig(),
    );
    final bloc = PlayerBloc(
      analytics: const NoopAnalyticsTracker(),
      service: player,
      saveListeningSummary: SaveListeningSummaryUseCase(
        repo: _NoopListeningSummaries(),
      ),
      checkpoints: _NoopCheckpoints(),
      buildQueue: BuildPlaybackQueueUseCase(),
      restorePlayback: restoreUseCase(),
      sessions: sessions,
      skipTrack: const SkipTrackUseCase(),
      commands: PlaybackCommandBusImpl(),
      listeningTracker: ListeningTracker.disabled(),
      moodWaveEngine: engine,
      newQueueItemId: () => 'queue-${++_slots}',
      newWaveSessionId: deterministicWaveIds ? () => 'wave-${++_waves}' : null,
      waveScope: scope,
    );
    if (awaitRestore) await _until(bloc, (s) => !s.isRestoring);
    final run = _Run(bloc: bloc, player: player, moods: moods);
    _runs.add(run);
    return run;
  }

  RestorePlaybackSessionUseCase restoreUseCase() =>
      RestorePlaybackSessionUseCase(
        sessions: sessions,
        tracks: _DbTracks(database),
        newQueueItemId: () => 'minted-${++_slots}',
        waveScope: scope,
      );

  /// A normal shutdown: the bloc flushes its last state.
  Future<void> shutdown(_Run run) async {
    await run.bloc.close();
    await run.player.close();
  }

  Future<List<WaveSessionTableData>> waveRows() =>
      database.select(database.waveSessionTable).get();

  Future<List<Object?>> snapshotRows() async => [
    ...(await database.select(database.playbackSessionTable).get()),
    ...(await database.select(database.playbackQueueItemTable).get()),
    ...(await waveRows()),
  ];

  Future<({File file, Future<void> Function() dispose})> legacyV21(
    List<String> seed,
  ) async {
    final dir = await Directory.systemTemp.createTemp('owlsonic_wave_v22_');
    final file = File('${dir.path}/legacy.sqlite');
    final db = AppDatabase(NativeDatabase(file));
    await db.customSelect('SELECT 1').get();
    await db.customStatement('DROP TABLE playback_queue_item_table');
    await db.customStatement('DROP TABLE IF EXISTS wave_session_table');
    await db.customStatement('''
CREATE TABLE playback_queue_item_table (
  session_id TEXT NOT NULL REFERENCES playback_session_table(id)
    ON DELETE CASCADE,
  queue_item_id TEXT NOT NULL,
  track_id TEXT NOT NULL REFERENCES track_table(id) ON DELETE CASCADE,
  position INTEGER NOT NULL,
  PRIMARY KEY (session_id, queue_item_id),
  UNIQUE (session_id, position)
)
''');
    for (final id in ['track-1', 'track-2']) {
      await db.customStatement(
        "INSERT INTO track_table (id, title, source_type, source_uri, "
        "path_to_file) VALUES ('$id', '$id', 'localFile', '/$id.mp3', '$id.mp3')",
      );
    }
    for (final statement in seed) {
      await db.customStatement(statement);
    }
    await db.customStatement('PRAGMA user_version = 21');
    await db.close();
    return (file: file, dispose: () => dir.delete(recursive: true));
  }

  Future<void> dispose() async {
    for (final run in _runs) {
      await run.bloc.close();
      await run.player.close();
    }
    await database.close();
  }
}

/// The real repository, which also tells a test when a write has landed.
class _RecordingSessions implements PlaybackSessionRepository {
  _RecordingSessions(AppDatabase database, WaveScope scope)
    : _inner = PlaybackSessionRepositoryImpl(database, waveScope: scope);

  final PlaybackSessionRepositoryImpl _inner;
  final _log = <PlaybackSession>[];

  /// Writes are lost, as when the process dies before they reach the disk.
  bool dropWrites = false;

  /// While set, every write waits here before it reaches the database.
  Completer<void>? writeGate;

  /// While set, a load waits here after it has read the database. Setting it
  /// re-arms [loaded].
  Completer<void>? get loadGate => _loadGate;
  set loadGate(Completer<void>? gate) {
    _loadGate = gate;
    _loadReached = Completer<void>();
  }

  Completer<void>? _loadGate;
  final _changed = StreamController<void>.broadcast();

  Future<void> written(
    int queueLength, {
    bool Function(PlaybackSession)? where,
  }) async {
    bool match() => _log.any(
      (s) => s.queueTrackIds.length == queueLength && (where?.call(s) ?? true),
    );
    if (match()) return;
    await _changed.stream
        .firstWhere((_) => match())
        .timeout(const Duration(seconds: 5));
  }

  Future<void> _record(
    PlaybackSession? session,
    Future<void> Function() write,
  ) async {
    await writeGate?.future;
    if (dropWrites) return;
    final result = await write();
    if (session != null) _log.add(session);
    _changed.add(null);
    return result;
  }

  var _loadReached = Completer<void>();

  /// Completes once a load has read the database (and waits at [loadGate]).
  Future<void> loaded() => _loadReached.future;

  @override
  Future<PlaybackSession?> load() async {
    final loaded = await _inner.load();
    if (!_loadReached.isCompleted) _loadReached.complete();
    await _loadGate?.future;
    return loaded;
  }

  @override
  Future<void> replace(PlaybackSession session) =>
      _record(session, () => _inner.replace(session));
  @override
  Future<void> updatePlayback(PlaybackSession session) =>
      _record(session, () => _inner.updatePlayback(session));
  @override
  Future<void> clear() => _record(null, _inner.clear);
}

class _DbTracks implements TrackRepository {
  _DbTracks(this.database);

  final AppDatabase database;

  @override
  Future<List<Track>> getTracksByIds(List<String> ids) async {
    final rows = await (database.select(
      database.trackTable,
    )..where((t) => t.id.isIn(ids))).get();
    return [
      for (final row in rows) _track(row.id, playable: row.pathToFile != null),
    ];
  }

  @override
  Future<List<Track>> getTracks() async => const [];
  @override
  Future<Track?> getTrackById(String id) async =>
      (await getTracksByIds([id])).firstOrNull;
  @override
  Future<List<Track>> searchTracks(
    String query, {
    required int limit,
    required int offset,
  }) async => const [];
  @override
  Future<void> updateMetadata(Track track) async {}
  @override
  Stream<void> watchChanges() => const Stream.empty();
}

Track _track(String id, {bool playable = true}) => Track(
  id: id,
  title: id,
  artists: const [Artist(id: 'artist', name: 'Artist')],
  duration: const Duration(minutes: 3),
  source: Source(type: SourceType.localFile, originalUrl: '/music/$id.mp3'),
  addedAt: DateTime.utc(2026),
  filePath: playable ? '$id.mp3' : null,
);

MoodMapTrack _moodTrack(String id, int index) => MoodMapTrack(
  track: _track(id),
  modelAnalysis: TrackEmotionAnalysis(
    id: 'emotion-$id',
    trackId: id,
    representation: MusicAnalysisRepresentation.audioEmotionGlobal.apiName,
    modelId: 'emotion',
    modelVersion: '1',
    preprocessingVersion: '1',
    contentRevision: 'audio:0',
    audioRevision: 0,
    valence: index * 0.01,
    arousal: index * 0.01,
    moodDistribution: MoodDistribution(const {'calm': 1}),
    analyzedAt: DateTime.utc(2026),
  ),
);

class _MoodMapMemory implements MoodMapRepository {
  _MoodMapMemory(this.tracks);

  final List<MoodMapTrack> tracks;
  int loadCalls = 0;
  int? holdCall;
  Completer<void>? hold;

  @override
  Future<List<MoodMapTrack>> loadTracks() async {
    loadCalls++;
    if (loadCalls == holdCall) await hold?.future;
    return tracks;
  }

  @override
  Future<void> resetPersonalPosition(String trackId) async {}
  @override
  Future<void> savePersonalPosition(PersonalMoodAdjustment adjustment) async {}
  @override
  Stream<void> watchChanges() => const Stream.empty();
}

class _FakeAudioPlayer implements AudioPlayerPort, ReorderableQueuePort {
  final position = StreamController<Duration>.broadcast();
  final duration = StreamController<Duration?>.broadcast();
  final playing = StreamController<bool>.broadcast();
  final index = StreamController<int?>.broadcast();
  final processing = StreamController<PlaybackProcessingState>.broadcast();
  List<Track> queue = [];
  int appendCalls = 0;

  @override
  Stream<Duration> get positionStream => position.stream;
  @override
  Stream<Duration?> get durationStream => duration.stream;
  @override
  Stream<int?> get indexStream => index.stream;
  @override
  Stream<bool> get playingStream => playing.stream;
  @override
  Stream<PlaybackProcessingState> get processingStream => processing.stream;
  @override
  List<int>? get shuffleIndices => null;

  @override
  Future<void> appendQueue(List<Track> tracks) async {
    appendCalls++;
    queue.addAll(tracks);
  }

  @override
  Future<void> removeQueueItemsAt(List<int> indices) async {
    for (final index in indices.toSet().toList()..sort((a, b) => b - a)) {
      if (index >= 0 && index < queue.length) queue.removeAt(index);
    }
  }

  @override
  Future<void> moveQueueItem(int from, int to) async =>
      queue.insert(to, queue.removeAt(from));
  @override
  Future<void> clearQueue() async => queue.clear();
  @override
  Future<void> dispose() async {}
  @override
  Future<void> pause() async => playing.add(false);
  @override
  Future<void> play() async => playing.add(true);
  @override
  Future<void> seek(Duration value) async => position.add(value);
  @override
  Future<void> seekToIndex(int value) async => index.add(value);
  @override
  Future<void> setLoopMode(PlaybackLoopMode mode) async {}
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> setQueue(
    List<Track> tracks, {
    int index = 0,
    Duration initialPosition = Duration.zero,
  }) async => queue = List.of(tracks);
  @override
  Future<void> setShuffleModeEnabled(bool enabled) async {}
  @override
  Future<void> skipToNext() async {}
  @override
  Future<void> skipToPrevious() async {}

  Future<void> close() async {
    await position.close();
    await duration.close();
    await playing.close();
    await index.close();
    await processing.close();
  }
}

class _EmptyGlobalEmbeddings implements TrackEmbeddingRepository {
  @override
  Future<void> deleteForTrack(String trackId) async {}
  @override
  Future<TrackEmbedding?> get({
    required String trackId,
    required TrackEmbeddingModality modality,
    required String modelId,
    required String modelVersion,
    required TrackEmbeddingProvider provider,
    String preprocessingVersion = TrackEmbedding.legacyPreprocessingVersion,
    String? contentRevision,
  }) async => null;
  @override
  Future<List<TrackEmbedding>> getBySpace({
    required TrackEmbeddingModality modality,
    required String modelId,
    required String modelVersion,
    required String preprocessingVersion,
    required TrackEmbeddingProvider provider,
  }) async => const [];
  @override
  Future<List<TrackEmbedding>> getForTrack(String trackId) async => const [];
  @override
  Future<void> save(TrackEmbedding embedding) async {}
}

class _EmptyTemporalEmbeddings implements TrackTemporalEmbeddingRepository {
  @override
  Future<TrackTemporalEmbedding?> get({
    required String trackId,
    required String representation,
    required String modelId,
    required String modelVersion,
    required String preprocessingVersion,
    required TrackEmbeddingProvider provider,
    required int audioRevision,
  }) async => null;
  @override
  Future<List<TrackTemporalEmbedding>> getBySpace({
    required String representation,
    required String modelId,
    required String modelVersion,
    required String preprocessingVersion,
    required TrackEmbeddingProvider provider,
  }) async => const [];
  @override
  Future<bool> save(TrackTemporalEmbedding embedding) async => true;
}

class _NoopListeningSummaries implements ListeningSummaryRepository {
  @override
  Future<ListeningStatsSummary> aggregate({required DateTime from}) async =>
      const ListeningStatsSummary(
        totalTracks: 0,
        totalTime: Duration.zero,
        uniqueArtists: 0,
        bySource: {},
      );
  @override
  Future<void> clear() async {}
  @override
  Future<List<String>> getRecentTrackIds({int limit = 20}) async => const [];
  @override
  Future<void> save(ListeningSummary record) async {}
  @override
  Stream<void> watchChanges() => const Stream.empty();
}

class _NoopCheckpoints implements ListeningCheckpointRepository {
  @override
  Future<void> clear(String id) async {}
  @override
  Future<ListeningCheckpoint?> load() async => null;
  @override
  Future<ListeningCheckpoint> save(Track track, Duration listenedDuration) =>
      throw UnimplementedError();
}
