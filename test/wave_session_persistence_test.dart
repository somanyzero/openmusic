import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull;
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
import 'package:owlsonic/layers/domain/entities/artist.dart';
import 'package:owlsonic/layers/domain/entities/listening_summary.dart';
import 'package:owlsonic/layers/domain/entities/mood_map.dart';
import 'package:owlsonic/layers/domain/entities/mood_wave.dart';
import 'package:owlsonic/layers/domain/entities/music_analysis.dart';
import 'package:owlsonic/layers/domain/entities/playback_session.dart';
import 'package:owlsonic/layers/domain/entities/queue_entry_provenance.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/services/wave_scope.dart';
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

/// A Wave is stored with the queue it generated and resumes after a restart
/// without regenerating anything.
void main() {
  late _World world;

  setUp(() async => world = await _World.create());
  tearDown(() => world.dispose());

  group('identity', () {
    test('every new Wave gets its own WaveSessionId', () async {
      final run = await world.boot();
      run.start();
      await _until(run.bloc, (s) => s.waveSession?.id == 'wave-1' && s.isReady);

      run.start(valence: 0.05);
      await _until(run.bloc, (s) => s.waveSession?.id == 'wave-2' && s.isReady);

      expect(run.bloc.state.waveSession!.id, isNot('wave-1'));
      expect(
        run.bloc.state.queueProvenance,
        everyElement(const QueueEntryProvenance.wave('wave-2')),
      );
    });

    test('the default generator never repeats an id', () async {
      final run = await world.boot(deterministicWaveIds: false);
      run.start();
      await _until(run.bloc, (s) => s.waveSession != null && s.isReady);
      final first = run.bloc.state.waveSession!.id;
      run.start();
      await _until(
        run.bloc,
        (s) => s.waveSession != null && s.waveSession!.id != first && s.isReady,
      );

      expect(first, isNot(run.bloc.state.waveSession!.id));
      expect(first, isNot(startsWith('wave-mood-')));
    });

    test('the id, slots and context survive a restart', () async {
      final first = await world.boot();
      first.start(radius: 0.6);
      await _until(first.bloc, (s) => s.queue.length == 5 && s.isReady);
      first.player.index.add(1);
      await _until(first.bloc, (s) => s.queue.length == 10 && s.isReady);
      final before = first.bloc.state;
      await world.shutdown(first);

      final second = await world.boot();
      final after = second.bloc.state;

      expect(after.waveSession, before.waveSession);
      expect(after.waveSession!.id, 'wave-1');
      expect(after.queueItemIds, before.queueItemIds);
      expect(after.queueProvenance, before.queueProvenance);
      expect(after.currentQueueItemId, before.currentQueueItemId);
      expect(after.currentIndex, 1);
      expect(after.waveSession!.generationCount, 2);
      expect(after.waveSession!.recentTrackIds, isNotEmpty);
      expect(after.waveSession!.cycleTrackIds, hasLength(10));
    });

    test('a restart does not regenerate or reset the Wave', () async {
      final first = await world.boot();
      first.start();
      await _until(first.bloc, (s) => s.queue.length == 5 && s.isReady);
      await world.shutdown(first);

      final second = await world.boot();

      expect(second.moods.loadCalls, 0);
      expect(second.player.appendCalls, 0);
      expect(second.bloc.state.queue, hasLength(5));
      expect(second.bloc.state.waveSession!.id, 'wave-1');
    });
  });

  group('provenance', () {
    test('Wave and manual slots stay distinguishable', () async {
      final first = await world.boot();
      first.start();
      await _until(first.bloc, (s) => s.queue.length == 5 && s.isReady);
      first.bloc.add(PlayerTracksAppended([_track('manual-a')]));
      await _until(first.bloc, (s) => s.queue.length == 6);
      await world.shutdown(first);

      final second = await world.boot();
      final provenance = second.bloc.state.queueProvenance;

      expect(
        provenance.take(5),
        everyElement(const QueueEntryProvenance.wave('wave-1')),
      );
      expect(provenance.last, const QueueEntryProvenance.manual());
      expect(second.bloc.state.queue.last.id, 'manual-a');
    });

    test('a Wave track queued again by hand is an independent slot', () async {
      final first = await world.boot();
      first.start();
      await _until(first.bloc, (s) => s.queue.length == 5 && s.isReady);
      final duplicated = first.bloc.state.queue[2];
      first.bloc.add(PlayerTracksAppended([duplicated]));
      await _until(first.bloc, (s) => s.queue.length == 6);
      await world.shutdown(first);

      final second = await world.boot();
      final state = second.bloc.state;
      final slots = [
        for (var i = 0; i < state.queue.length; i++)
          if (state.queue[i].id == duplicated.id) i,
      ];

      expect(slots, [2, 5]);
      expect(state.queueItemIds[2], isNot(state.queueItemIds[5]));
      expect(
        state.queueProvenance[2],
        const QueueEntryProvenance.wave('wave-1'),
      );
      expect(state.queueProvenance[5], const QueueEntryProvenance.manual());

      // Removing one of them leaves the other one queued.
      second.bloc.add(PlayerQueueItemRemoved(state.queueItemIds[5]));
      await _until(second.bloc, (s) => s.queue.length == 5);
      expect(second.bloc.state.queue[2].id, duplicated.id);
      expect(second.bloc.state.queueItemIds[2], state.queueItemIds[2]);
      await world.shutdown(second);

      final third = await world.boot();
      expect(third.bloc.state.queueItemIds, second.bloc.state.queueItemIds);
      expect(third.bloc.state.queue[2].id, duplicated.id);
    });

    test('a reordered queue keeps each slot with its provenance', () async {
      final first = await world.boot();
      first.start();
      await _until(first.bloc, (s) => s.queue.length == 5 && s.isReady);
      first.bloc.add(PlayerTracksAppended([_track('manual-a')]));
      await _until(first.bloc, (s) => s.queue.length == 6);
      final movedId = first.bloc.state.queueItemIds.last;
      first.bloc.add(PlayerQueueItemMoved(from: 5, to: 1));
      await _until(first.bloc, (s) => s.queueItemIds[1] == movedId);
      await world.shutdown(first);

      final second = await world.boot();

      expect(second.bloc.state.queueItemIds[1], movedId);
      expect(
        second.bloc.state.queueProvenance[1],
        const QueueEntryProvenance.manual(),
      );
      expect(
        second.bloc.state.queueProvenance[0],
        const QueueEntryProvenance.wave('wave-1'),
      );
    });

    test('the playing slot is restored, not just its track', () async {
      final first = await world.boot();
      first.start();
      await _until(first.bloc, (s) => s.queue.length == 5 && s.isReady);
      first.player.index.add(3);
      await _until(first.bloc, (s) => s.currentIndex == 3);
      final playing = first.bloc.state.currentQueueItemId;
      await world.shutdown(first);

      final second = await world.boot();

      expect(second.bloc.state.currentIndex, 3);
      expect(second.bloc.state.currentQueueItemId, playing);
    });
  });

  group('context', () {
    test('the seed and Mood settings survive', () async {
      final first = await world.boot();
      first.bloc.add(PlayerQueueSet([_track('manual-a')], autoPlay: false));
      await _until(first.bloc, (s) => s.queue.length == 1);
      first.start();
      await _until(first.bloc, (s) => s.queue.length == 5 && s.isReady);
      first.bloc.add(
        PlayerWaveMoodSettingsUpdated(
          mode: MoodWaveMode.calm,
          radius: 0.75,
          targetValence: 0.2,
          targetArousal: -0.1,
        ),
      );
      await _until(
        first.bloc,
        (s) =>
            (s.waveSession?.source as MoodWaveSource?)?.mode ==
            MoodWaveMode.calm,
      );
      await world.shutdown(first);

      final second = await world.boot();
      final session = second.bloc.state.waveSession!;
      final source = session.source as MoodWaveSource;

      expect(session.seedTrackId, 'manual-a');
      expect(source.mode, MoodWaveMode.calm);
      expect(source.radius, 0.75);
      expect(source.userTarget, MoodPoint(valence: 0.2, arousal: -0.1));
      expect(source.effectiveTarget, source.userTarget);
    });

    test('Track and Artist Waves round-trip their source', () async {
      final repository = world.sessions;
      final tracks = WaveSession.startTrack(
        id: 'wave-t',
        trackId: 'track-1',
        trackTitle: 'Title',
        imageUrl: 'art.png',
        seedAudioRevision: 2,
        startedAt: DateTime.now(),
      ).recordPlayed('track-2').withGeneratedTracks(['track-3']);
      await repository.replace(_snapshot(['track-1'], wave: tracks));
      expect((await repository.load())!.waveSession, tracks);

      final artist =
          WaveSession.startArtist(
            id: 'wave-a',
            artistId: 'artist-1',
            artistName: 'Name',
            startedAt: DateTime.now(),
          ).withSource(
            ArtistWaveSource(
              artistId: 'artist-1',
              artistName: 'Name',
              globalProfileTrackIds: const ['track-1', 'track-2'],
              representativeTrackIds: const ['track-3'],
            ),
          );
      await repository.replace(_snapshot(['track-1'], wave: artist));
      final loaded = (await repository.load())!.waveSession;
      expect(loaded, artist);
      expect(await world.waveRows(), hasLength(1), reason: 'one active Wave');
    });

    test('continuing a restored Wave adds no duplicate slots', () async {
      final first = await world.boot();
      first.start();
      await _until(first.bloc, (s) => s.queue.length == 5 && s.isReady);
      await world.shutdown(first);
      final second = await world.boot();
      final restoredSlots = second.bloc.state.queueItemIds;

      second.player.index.add(1);
      await _until(second.bloc, (s) => s.queue.length == 10 && s.isReady);

      final ids = second.bloc.state.queue.map((track) => track.id).toList();
      expect(ids.toSet(), hasLength(10));
      expect(second.bloc.state.queueItemIds.take(5), restoredSlots);
      expect(second.moods.loadCalls, 1);
      expect(second.player.appendCalls, 1);
      expect(
        second.bloc.state.queueProvenance,
        everyElement(const QueueEntryProvenance.wave('wave-1')),
      );
    });

    test('restoring twice is idempotent', () async {
      final first = await world.boot();
      first.start();
      await _until(first.bloc, (s) => s.queue.length == 5 && s.isReady);
      await world.shutdown(first);
      final before = await world.snapshotRows();

      final restore = world.restoreUseCase();
      final one = await restore();
      final two = await restore();
      final three = await restore();

      expect(two, one);
      expect(three, one);
      expect(await world.snapshotRows(), before);

      final run = await world.boot();
      final restored = run.bloc.state;
      run.bloc.add(PlayerRestoreRequested());
      run.bloc.add(PlayerRestoreRequested());
      await world.shutdown(run);
      final again = await world.boot();

      expect(again.bloc.state.queueItemIds, restored.queueItemIds);
      expect(again.bloc.state.waveSession, restored.waveSession);
      expect(again.bloc.state.queue, hasLength(5));
      expect(again.player.appendCalls, 0);
    });

    test('a restored Wave is ready or waiting, never generating', () async {
      final first = await world.boot();
      first.start();
      await _until(first.bloc, (s) => s.queue.length == 5 && s.isReady);
      first.player.index.add(3);
      await _until(first.bloc, (s) => s.queue.length == 10 && s.isReady);
      first.player.index.add(0);
      await _until(first.bloc, (s) => s.currentIndex == 0);
      await world.shutdown(first);

      final ready = await world.boot();
      expect(
        ready.bloc.state.waveContinuationStatus,
        WaveContinuationStatus.ready,
      );
      await world.shutdown(ready);

      final tail = await world.boot();
      tail.player.index.add(9);
      await _until(tail.bloc, (s) => s.currentIndex == 9);
      await world.shutdown(tail);

      final waiting = await world.boot();
      expect(
        waiting.bloc.state.waveContinuationStatus,
        WaveContinuationStatus.waiting,
      );
      expect(waiting.moods.loadCalls, 0);
    });
  });

  group('lifecycle', () {
    test(
      'stopping ends the Wave, keeps the playing slot, and stays ended',
      () async {
        final first = await world.boot();
        first.start();
        await _until(first.bloc, (s) => s.queue.length == 5 && s.isReady);
        final playing = first.bloc.state.currentQueueItemId;
        first.bloc.add(PlayerWaveStopped());
        await _until(
          first.bloc,
          (s) => s.waveSession == null && s.queue.length == 1,
        );
        await world.shutdown(first);

        final second = await world.boot();

        expect(second.bloc.state.waveSession, isNull);
        expect(
          second.bloc.state.waveContinuationStatus,
          WaveContinuationStatus.inactive,
        );
        expect(second.bloc.state.queueItemIds, [playing]);
        // The slot was made by that Wave, so it keeps saying so.
        expect(second.bloc.state.queueProvenance, [
          const QueueEntryProvenance.wave('wave-1'),
        ]);
        expect((await world.waveRows()).single.state, 'ended');
        second.player.index.add(0);
        expect(second.moods.loadCalls, 0);
      },
    );

    test('replacing the queue drops the ended Wave row', () async {
      final first = await world.boot();
      first.start();
      await _until(first.bloc, (s) => s.queue.length == 5 && s.isReady);
      first.bloc.add(PlayerWaveStopped());
      await _until(
        first.bloc,
        (s) => s.waveSession == null && s.queue.length == 1,
      );
      first.bloc.add(PlayerQueueSet([_track('manual-a')], autoPlay: false));
      await _until(first.bloc, (s) => s.queue.single.id == 'manual-a');
      await world.shutdown(first);

      expect(await world.waveRows(), isEmpty);
      final second = await world.boot();
      expect(second.bloc.state.queueProvenance, [
        const QueueEntryProvenance.manual(),
      ]);
    });

    test('a Wave that found nothing is still stored and resumable', () async {
      final first = await world.boot(trackCount: 0);
      first.bloc.add(PlayerQueueSet([_track('manual-a')], autoPlay: false));
      await _until(first.bloc, (s) => s.queue.length == 1);
      first.start();
      await _until(first.bloc, (s) => s.isWaveWaiting);
      await world.shutdown(first);

      final second = await world.boot(trackCount: 0);

      expect(second.bloc.state.waveSession!.id, 'wave-1');
      expect(second.bloc.state.isWaveWaiting, isTrue);
      expect(second.bloc.state.queue.single.id, 'manual-a');
    });
  });

  group('unavailable tracks', () {
    test(
      'deleted tracks drop their slots; the rest keeps ids and provenance',
      () async {
        final first = await world.boot();
        first.start();
        await _until(first.bloc, (s) => s.queue.length == 5 && s.isReady);
        final queue = first.bloc.state.queue;
        final slots = first.bloc.state.queueItemIds;
        await world.shutdown(first);
        await (world.database.delete(
          world.database.trackTable,
        )..where((t) => t.id.equals(queue[1].id))).go();

        final second = await world.boot();

        expect(second.bloc.state.queue.map((t) => t.id), [
          queue[0].id,
          ...queue.skip(2).map((t) => t.id),
        ]);
        expect(second.bloc.state.queueItemIds, [slots[0], ...slots.skip(2)]);
        expect(second.bloc.state.queueProvenance, hasLength(4));
        expect(second.bloc.state.waveSession!.id, 'wave-1');
      },
    );

    test('a deleted seed track does not break restoring', () async {
      final session = WaveSession.startTrack(
        id: 'wave-seed',
        trackId: 'gone',
        startedAt: DateTime.now(),
      );
      await world.sessions.replace(
        _snapshot(['track-1', 'track-2'], wave: session, wave1: true),
      );

      final run = await world.boot();

      expect(run.bloc.state.queue, hasLength(2));
      expect(run.bloc.state.waveSession!.id, 'wave-seed');
    });

    test(
      'tracks that cannot be played are filtered in step with provenance',
      () async {
        await world.sessions.replace(
          _snapshot(
            ['track-1', 'unplayable', 'track-2'],
            wave: WaveSession.startTrack(
              id: 'wave-x',
              trackId: 'track-1',
              startedAt: DateTime.now(),
            ),
            provenance: [
              const QueueEntryProvenance.wave('wave-x'),
              const QueueEntryProvenance.manual(),
              const QueueEntryProvenance.wave('wave-x'),
            ],
          ),
        );

        final restored = (await world.restoreUseCase()())!;

        expect(restored.tracks.map((t) => t.id), ['track-1', 'track-2']);
        expect(restored.queueProvenance, [
          const QueueEntryProvenance.wave('wave-x'),
          const QueueEntryProvenance.wave('wave-x'),
        ]);
        final saved = (await world.sessions.load())!;
        expect(saved.queueProvenance, restored.queueProvenance);
      },
    );

    test(
      'an unreadable Wave row keeps the queue and drops only the Wave',
      () async {
        final session = WaveSession.startTrack(
          id: 'wave-bad',
          trackId: 'track-1',
          startedAt: DateTime.now(),
        );
        await world.sessions.replace(
          _snapshot(['track-1', 'track-2'], wave: session, wave1: true),
        );
        await world.database.customStatement(
          "UPDATE wave_session_table SET source_json = 'not json'",
        );

        final run = await world.boot();

        expect(run.bloc.state.queue, hasLength(2));
        expect(run.bloc.state.waveSession, isNull);
      },
    );
  });

  group('accounts', () {
    test('signing out purges the Wave but keeps local slots', () async {
      final first = await world.boot();
      first.start();
      await _until(first.bloc, (s) => s.queue.length == 5 && s.isReady);
      await world.shutdown(first);
      expect(await world.waveRows(), hasLength(1));

      await CloudLocalStore(world.database).purgeCloudData();

      expect(await world.waveRows(), isEmpty);
      final loaded = (await world.sessions.load())!;
      expect(loaded.waveSession, isNull);
      expect(loaded.queueTrackIds, hasLength(5));
      expect(
        loaded.queueProvenance,
        everyElement(const QueueEntryProvenance.manual()),
      );
      final second = await world.boot();
      expect(second.bloc.state.waveSession, isNull);
      expect(second.bloc.state.queue, hasLength(5));
    });

    test('a stale position write cannot bring the Wave back', () async {
      final wave = WaveSession.startTrack(
        id: 'wave-old',
        trackId: 'track-1',
        startedAt: DateTime.now(),
      );
      final snapshot = _snapshot(
        ['track-1', 'track-2'],
        wave: wave,
        wave1: true,
      );
      await world.sessions.replace(snapshot);
      await CloudLocalStore(world.database).purgeCloudData();

      await world.sessions.updatePlayback(
        snapshot.copyWith(waveSession: wave.recordPlayed('track-1')),
      );

      expect(await world.waveRows(), isEmpty);
      expect((await world.sessions.load())!.waveSession, isNull);
    });

    test('purging never touches the user own track rows', () async {
      await world.sessions.replace(_snapshot(['track-1']));
      final before = await world.database
          .select(world.database.trackTable)
          .get();

      await CloudLocalStore(world.database).purgeCloudData();

      expect(
        await world.database.select(world.database.trackTable).get(),
        before,
      );
    });
  });

  group('offline', () {
    test('restoring reads only local storage', () async {
      final first = await world.boot();
      first.start();
      await _until(first.bloc, (s) => s.queue.length == 5 && s.isReady);
      await world.shutdown(first);

      final second = await world.boot();

      expect(second.moods.loadCalls, 0, reason: 'no recommendation lookup');
      expect(second.player.appendCalls, 0);
      expect(second.bloc.state.queue, hasLength(5));
      expect(second.bloc.state.isRestoring, isFalse);
    });
  });

  group('interrupted persistence', () {
    test(
      'a failed write leaves both the queue and the Wave as they were',
      () async {
        final wave = WaveSession.startTrack(
          id: 'wave-1',
          trackId: 'track-1',
          startedAt: DateTime.now(),
        );
        await world.sessions.replace(
          _snapshot(['track-1', 'track-2'], wave: wave, wave1: true),
        );
        final before = await world.snapshotRows();

        await expectLater(
          world.sessions.replace(
            _snapshot(
              ['track-1', 'no-such-track'],
              wave: WaveSession.startTrack(
                id: 'wave-2',
                trackId: 'track-2',
                startedAt: DateTime.now(),
              ),
              provenance: [
                const QueueEntryProvenance.wave('wave-2'),
                const QueueEntryProvenance.wave('wave-2'),
              ],
            ),
          ),
          throwsA(anything),
        );

        expect(await world.snapshotRows(), before);
        expect((await world.sessions.load())!.waveSession!.id, 'wave-1');
      },
    );

    test('a slot cannot point at a Wave that was never stored', () async {
      await expectLater(
        world.sessions.replace(
          _snapshot(
            ['track-1'],
            provenance: [const QueueEntryProvenance.wave('nobody')],
          ),
        ),
        throwsA(anything),
      );

      expect(await world.sessions.load(), isNull);
      expect(await world.waveRows(), isEmpty);
    });

    test('a provenance list of the wrong length is rejected', () async {
      await expectLater(
        world.sessions.replace(
          _snapshot(
            ['track-1', 'track-2'],
            provenance: [const QueueEntryProvenance.manual()],
          ),
        ),
        throwsArgumentError,
      );
      expect(await world.sessions.load(), isNull);
    });

    test(
      'a process killed before a stop was stored resumes consistently',
      () async {
        final run = await world.boot();
        run.start();
        await _until(run.bloc, (s) => s.queue.length == 5 && s.isReady);
        await world.sessions.written(5);

        // The stop below is applied in memory only: the process is "killed"
        // before its write, so the database keeps the earlier, complete state.
        world.sessions.dropWrites = true;
        run.bloc.add(PlayerWaveStopped());
        await _until(run.bloc, (s) => s.waveSession == null);
        await world.shutdown(run);
        world.sessions.dropWrites = false;

        final restart = await world.boot();

        expect(restart.bloc.state.waveSession!.id, 'wave-1');
        expect(restart.bloc.state.queue, hasLength(5));
        expect(
          restart.bloc.state.queueProvenance,
          everyElement(const QueueEntryProvenance.wave('wave-1')),
        );
      },
    );

    test(
      'a killed process keeps the latest playing slot and cooldown',
      () async {
        final run = await world.boot();
        run.start();
        await _until(run.bloc, (s) => s.queue.length == 5 && s.isReady);
        run.player.index.add(2);
        await _until(run.bloc, (s) => s.currentIndex == 2);
        await world.sessions.written(
          run.bloc.state.queue.length,
          where: (s) => s.currentQueuePosition == 2,
        );

        // No close(): this is what a killed process leaves behind.
        final saved = (await world.sessions.load())!;
        expect(saved.currentQueuePosition, 2);
        expect(saved.waveSession!.recentTrackIds, isNotEmpty);
        expect(saved.waveSession!.id, 'wave-1');
      },
    );
  });

  group('migration', () {
    test('v21 data survives the upgrade to v22', () async {
      final legacy = await world.legacyV21([
        "INSERT INTO playback_session_table (id, current_track_id, "
            "current_queue_item_id, current_queue_position, "
            "position_milliseconds, shuffle_enabled, loop_mode, updated_at) "
            "VALUES ('current', 'track-2', 'slot-3', 2, 41000, 1, 'all', 1700000000)",
        for (final (index, entry) in [
          ('slot-1', 'track-1'),
          ('slot-2', 'track-2'),
          ('slot-3', 'track-1'),
        ].indexed)
          "INSERT INTO playback_queue_item_table (session_id, queue_item_id, "
              "track_id, position) VALUES ('current', '${entry.$1}', '${entry.$2}', $index)",
      ]);
      addTearDown(legacy.dispose);

      final db = AppDatabase(NativeDatabase(legacy.file));
      addTearDown(db.close);
      final repository = PlaybackSessionRepositoryImpl(db);
      final loaded = (await repository.load())!;

      expect(loaded.queueTrackIds, ['track-1', 'track-2', 'track-1']);
      expect(loaded.queueItemIds, ['slot-1', 'slot-2', 'slot-3']);
      expect(loaded.currentQueueItemId, 'slot-3');
      expect(loaded.position, const Duration(seconds: 41));
      expect(loaded.shuffleEnabled, isTrue);
      expect(loaded.loopMode, PlaybackLoopMode.all);
      expect(
        loaded.queueProvenance,
        everyElement(const QueueEntryProvenance.manual()),
      );
      expect(loaded.waveSession, isNull);
      final version = await db.customSelect('PRAGMA user_version').getSingle();
      expect(version.read<int>('user_version'), 27);

      // The upgraded database can now store a Wave next to that queue.
      final wave = WaveSession.startTrack(
        id: 'wave-new',
        trackId: 'track-1',
        startedAt: DateTime.now(),
      );
      await repository.replace(
        loaded.copyWith(
          waveSession: wave,
          queueProvenance: [
            const QueueEntryProvenance.manual(),
            const QueueEntryProvenance.wave('wave-new'),
            const QueueEntryProvenance.manual(),
          ],
        ),
      );
      final stored = (await repository.load())!;
      expect(stored.waveSession, wave);
      expect(stored.queueItemIds, ['slot-1', 'slot-2', 'slot-3']);
    });

    test('a half applied v22 step resumes without losing the queue', () async {
      final legacy = await world.legacyV21([
        "INSERT INTO playback_session_table (id, current_track_id, "
            "current_queue_item_id, current_queue_position, "
            "position_milliseconds, shuffle_enabled, loop_mode, updated_at) "
            "VALUES ('current', 'track-1', 's1', 0, 0, 0, 'off', 1700000000)",
        "INSERT INTO playback_queue_item_table (session_id, queue_item_id, "
            "track_id, position) VALUES ('current', 's1', 'track-1', 0)",
        // The table exists already, as after an interrupted earlier attempt.
        'CREATE TABLE wave_session_table (id TEXT NOT NULL PRIMARY KEY, '
            'state TEXT NOT NULL, owner_key TEXT NOT NULL, '
            'source_type TEXT NOT NULL, '
            'source_json TEXT NOT NULL, seed_track_id TEXT, '
            'seed_audio_revision INTEGER, recent_track_ids_json TEXT NOT NULL, '
            'profile_track_ids_json TEXT NOT NULL, '
            'cycle_track_ids_json TEXT NOT NULL, generation_count INTEGER NOT NULL, '
            'started_at_micros INTEGER NOT NULL, updated_at INTEGER NOT NULL)',
      ]);
      addTearDown(legacy.dispose);

      final db = AppDatabase(NativeDatabase(legacy.file));
      addTearDown(db.close);

      final repository = PlaybackSessionRepositoryImpl(db);
      final loaded = (await repository.load())!;
      expect(loaded.queueItemIds, ['s1']);

      final wave = WaveSession.startTrack(
        id: 'wave-late',
        trackId: 'track-1',
        startedAt: DateTime.now(),
      );
      await repository.replace(
        loaded.copyWith(
          waveSession: wave,
          queueProvenance: [const QueueEntryProvenance.wave('wave-late')],
        ),
      );
      expect((await repository.load())!.queueProvenance, [
        const QueueEntryProvenance.wave('wave-late'),
      ]);
      final dangling = await db.customSelect('PRAGMA foreign_key_check').get();
      expect(dangling, isEmpty);
    });
  });
}

PlaybackSession _snapshot(
  List<String> trackIds, {
  WaveSession? wave,
  List<QueueEntryProvenance>? provenance,
  bool wave1 = false,
}) => PlaybackSession(
  queueTrackIds: trackIds,
  queueItemIds: [for (var i = 0; i < trackIds.length; i++) 'slot-${i + 1}'],
  currentTrackId: trackIds.first,
  currentQueueItemId: 'slot-1',
  currentQueuePosition: 0,
  queueProvenance:
      provenance ??
      (wave1 && wave != null
          ? [for (final _ in trackIds) QueueEntryProvenance.wave(wave.id)]
          : null),
  waveSession: wave,
  // A default scope: the signed-out device, nothing has ended yet.
  waveOwner: WaveOwner.local,
  waveScopeGeneration: 0,
  position: Duration.zero,
  shuffleEnabled: false,
  loopMode: PlaybackLoopMode.off,
  updatedAt: DateTime.utc(2026),
);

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
  _World._(this.database) : sessions = _RecordingSessions(database);

  final AppDatabase database;
  final _RecordingSessions sessions;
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
    return _World._(database);
  }

  Future<_Run> boot({
    int trackCount = 12,
    bool deterministicWaveIds = true,
  }) async {
    final player = _FakeAudioPlayer();
    final moods = _MoodMapMemory(
      List.generate(trackCount, (index) => _moodTrack('track-$index', index)),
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
    );
    await _until(bloc, (s) => !s.isRestoring);
    final run = _Run(bloc: bloc, player: player, moods: moods);
    _runs.add(run);
    return run;
  }

  RestorePlaybackSessionUseCase restoreUseCase() =>
      RestorePlaybackSessionUseCase(
        sessions: sessions,
        tracks: _DbTracks(database),
        newQueueItemId: () => 'minted-${++_slots}',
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
  _RecordingSessions(AppDatabase database)
    : _inner = PlaybackSessionRepositoryImpl(database);

  final PlaybackSessionRepositoryImpl _inner;
  final _log = <PlaybackSession>[];

  /// Writes are lost, as when the process dies before they reach the disk.
  bool dropWrites = false;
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
    if (dropWrites) return;
    final result = await write();
    if (session != null) _log.add(session);
    _changed.add(null);
    return result;
  }

  @override
  Future<PlaybackSession?> load() => _inner.load();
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

  @override
  Future<List<MoodMapTrack>> loadTracks() async {
    loadCalls++;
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
