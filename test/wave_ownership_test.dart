import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/network/owlsonic/auth_session.dart';
import 'package:owlsonic/core/services/cloud/cloud_sync_coordinator.dart';
import 'package:owlsonic/core/services/cloud/sync_engine.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/repositories/cloud_local_store.dart';
import 'package:owlsonic/layers/data/repositories/playback_session_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/wave_session_store.dart';
import 'package:owlsonic/layers/domain/entities/artist.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_models.dart';
import 'package:owlsonic/layers/domain/entities/playback_session.dart';
import 'package:owlsonic/layers/domain/entities/queue_entry_provenance.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/wave_session.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';
import 'package:owlsonic/layers/domain/repositories/cloud_repositories.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:owlsonic/layers/domain/services/wave_scope.dart';
import 'package:owlsonic/layers/domain/usecases/restore_playback_session_use_case.dart';

import 'owlsonic_sync_apply_test.dart' as sync;
import 'support/fake_owlsonic_backend.dart';

/// A Wave is owned by one account (or the signed-out device) from its first
/// write. These tests run the real repository, store, session and
/// coordinator against a database file that outlives each "app run".
void main() {
  late Directory dir;
  late File file;
  late MemoryTokenStore tokenStore;
  late _Owner ownerStore;
  late _Accounts accounts;
  final devices = <_Device>[];

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('owl-wave-owner');
    file = File('${dir.path}/app.sqlite');
    tokenStore = MemoryTokenStore();
    ownerStore = _Owner();
    accounts = _Accounts();
  });

  tearDown(() async {
    for (final device in devices) {
      await device.close();
    }
    devices.clear();
    await dir.delete(recursive: true);
  });

  /// One run of the app on the same files, session and preferences.
  Future<_Device> open({
    bool failPurge = false,
    Completer<void>? purgeGate,
    DateTime Function()? clock,
  }) async {
    final device = await _Device.open(
      file: file,
      tokens: tokenStore,
      owner: ownerStore,
      accounts: accounts,
      failPurge: failPurge,
      purgeGate: purgeGate,
      clock: clock,
    );
    devices.add(device);
    return device;
  }

  /// A signed-in run, as after `/v1/me` confirmed [accountId].
  Future<_Device> signedInAs(
    String accountId, {
    bool failPurge = false,
    Completer<void>? purgeGate,
    DateTime Function()? clock,
  }) async {
    final device = await open(
      failPurge: failPurge,
      purgeGate: purgeGate,
      clock: clock,
    );
    await device.start();
    await device.signIn(accountId);
    expect(device.scope.owner, WaveOwner.account(accountId));
    return device;
  }

  Future<void> restart(_Device device) => device.close();

  group('1-2: a Wave of A is not readable or restorable by B', () {
    test('B cannot read it, even though the row is still active', () async {
      final d = await signedInAs('user-a');
      await d.repo.replace(d.snapshot(wave: _wave('wave-a')));

      d.scope.bind(WaveOwner.account('user-b'));

      final seen = (await d.repo.load())!;
      expect(seen.waveSession, isNull);
      expect(seen.queueProvenance, everyElement(_manual));
      final row = (await d.waveRows()).single;
      expect(row.ownerKey, 'account:user-a');
      expect(row.state, 'active', reason: 'only the owner filter hides it');
    });

    test('B cannot restore it', () async {
      final d = await signedInAs('user-a');
      await d.repo.replace(d.snapshot(wave: _wave('wave-a')));
      d.scope.bind(WaveOwner.account('user-b'));

      final restored = (await d.restoreUseCase()())!;

      expect(restored.waveSession, isNull);
      expect(restored.queueProvenance, everyElement(_manual));
      expect(restored.tracks, hasLength(2), reason: 'the queue itself stays');
      final row = (await d.waveRows()).single;
      expect(row.ownerKey, 'account:user-a');
    });

    test('the owner itself still restores it', () async {
      final d = await signedInAs('user-a');
      await d.repo.replace(d.snapshot(wave: _wave('wave-a')));

      final restored = (await d.restoreUseCase()())!;

      expect(restored.waveSession!.id, 'wave-a');
      expect(restored.queueProvenance, [
        const QueueEntryProvenance.wave('wave-a'),
        _manual,
      ]);
    });
  });

  group('3: sign-out hides the Wave before the purge ends', () {
    test('it is gone for readers while the purge is still running', () async {
      final gate = Completer<void>();
      final d = await signedInAs('user-a');
      d.local.gate = gate;
      await d.repo.replace(d.snapshot(wave: _wave('wave-a')));

      await d.session.signOut();
      await pumpEventQueue();

      expect(d.local.purgeEntered, isTrue);
      expect((await d.repo.load())!.waveSession, isNull);
      expect(await d.waveRows(), hasLength(1), reason: 'the purge has not run');
      expect(
        (await d.waveRows()).single.state,
        'ended',
        reason: 'ended durably, without waiting for the purge',
      );

      gate.complete();
      await pumpEventQueue();
      expect(await d.waveRows(), isEmpty);
    });
  });

  group('4-6: a failed purge and restarts', () {
    test(
      '4: after a failed purge B still cannot reach the Wave of A',
      () async {
        final d = await signedInAs('user-a', failPurge: true);
        await d.repo.replace(d.snapshot(wave: _wave('wave-a')));
        final stale = d.snapshot(wave: _wave('wave-a'));

        await d.signOut();
        expect((await d.waveRows()).single.ownerKey, 'account:user-a');
        expect((await d.repo.load())!.waveSession, isNull);

        await d.signIn('user-b');
        expect(
          d.scope.owner,
          isNull,
          reason: 'B is not verified: no purge ran',
        );
        expect((await d.repo.load())!.waveSession, isNull);
        d.scope.bind(WaveOwner.account('user-b'));
        expect((await d.repo.load())!.waveSession, isNull);

        await d.repo.updatePlayback(stale);
        await d.repo.replace(stale);
        expect(
          (await d.repo.load())!.waveSession,
          isNull,
          reason: 'A\'s write does not bring the Wave back for B',
        );
        expect(
          (await d.waveRows()).map((r) => r.ownerKey),
          everyElement('account:user-a'),
          reason: 'whatever is left is still A\'s',
        );
      },
    );

    test('4b: a Wave of B removes what an earlier owner left behind', () async {
      final d = await signedInAs('user-a', failPurge: true);
      await d.repo.replace(d.snapshot(wave: _wave('wave-a')));
      await d.signOut();
      await d.signIn('user-b');
      d.scope.bind(WaveOwner.account('user-b'));

      await d.repo.replace(d.snapshot(wave: _wave('wave-b')));

      expect((await d.waveRows()).map((r) => r.id), ['wave-b']);
      expect((await d.repo.load())!.waveSession!.id, 'wave-b');
    });

    test('5: signed out and restarted, A\'s Wave stays hidden', () async {
      final d = await signedInAs('user-a', failPurge: true);
      await d.repo.replace(d.snapshot(wave: _wave('wave-a')));
      await d.signOut();
      await restart(d);

      final next = await open(failPurge: true);
      await next.start();

      expect(next.scope.owner, WaveOwner.local);
      final loaded = (await next.repo.load())!;
      expect(loaded.waveSession, isNull);
      expect(loaded.queueProvenance, everyElement(_manual));
      expect(loaded.queueItemIds, ['s1', 's2']);
      expect(
        ownerStore.value,
        'user-a',
        reason: 'the failed purge left the cloud owner behind',
      );
    });

    test('6: A to B to A with restarts never adopts across accounts', () async {
      var d = await signedInAs('user-a', failPurge: true);
      await d.repo.replace(d.snapshot(wave: _wave('wave-a')));
      await d.signOut();
      await restart(d);

      // B signs in; the purge of A still fails, so B is never verified.
      d = await open(failPurge: true);
      await d.start();
      await d.signIn('user-b');
      expect(d.scope.owner, isNull);
      await restart(d);

      // The app restarts with B's session and A's owner left in preferences:
      // that preference is not proof the session is A's.
      d = await open(failPurge: true);
      await d.start();
      expect(ownerStore.value, 'user-a');
      expect(d.scope.owner, isNull, reason: 'A\'s id is not B\'s session');
      expect((await d.repo.load())!.waveSession, isNull);
      expect((await d.restoreUseCase()())!.waveSession, isNull);

      // A signs in again: its Wave ended when it signed out.
      await d.signOut();
      await d.signIn('user-a');
      expect(d.scope.owner, WaveOwner.account('user-a'));
      expect((await d.repo.load())!.waveSession, isNull);
      expect((await d.waveRows()).where((r) => r.state == 'active'), isEmpty);
    });
  });

  group('7-8: stale and unfenced writers', () {
    test(
      '7: a write whose context ends before it commits is rejected',
      () async {
        late _Device d;
        var flip = false;
        d = await signedInAs(
          'user-a',
          clock: () {
            // Runs inside the transaction, after the writer was admitted.
            if (flip) d.scope.bind(WaveOwner.account('user-b'));
            return DateTime.utc(2026);
          },
        );
        final write = d.snapshot(wave: _wave('wave-a'));

        flip = true;
        await d.repo.replace(write);

        expect(
          await d.waveRows(),
          isEmpty,
          reason: 'rolled back, not left over',
        );
        final kept = (await d.repo.load())!;
        expect(kept.queueTrackIds, ['t1', 't2'], reason: 'the queue is kept');
        expect(kept.queueProvenance, everyElement(_manual));
        expect(kept.waveSession, isNull);
      },
    );

    test('7b: a write from before the account changed is rejected', () async {
      final d = await signedInAs('user-a');
      final stale = d.snapshot(wave: _wave('wave-a'));
      d.local.switchWaveOwner(WaveOwner.account('user-b'));
      await pumpEventQueue();

      await d.repo.replace(stale);
      await d.repo.updatePlayback(stale);

      expect(await d.waveRows(), isEmpty);
      expect((await d.repo.load())!.waveSession, isNull);
    });

    test('8: an unfenced caller cannot recreate an invalidated Wave', () async {
      final d = await signedInAs('user-a');
      final wave = _wave('wave-a');
      await d.repo.replace(d.snapshot(wave: wave));
      await d.signOut();

      final unfenced = PlaybackSession(
        queueTrackIds: const ['t1', 't2'],
        queueItemIds: const ['s1', 's2'],
        currentTrackId: 't1',
        currentQueueItemId: 's1',
        currentQueuePosition: 0,
        queueProvenance: const [QueueEntryProvenance.wave('wave-a'), _manual],
        waveSession: wave,
        position: Duration.zero,
        shuffleEnabled: false,
        loopMode: PlaybackLoopMode.off,
        updatedAt: DateTime.utc(2026),
      );
      await d.repo.replace(unfenced);
      await d.repo.updatePlayback(unfenced);

      expect((await d.repo.load())!.waveSession, isNull);
      expect((await d.waveRows()).where((r) => r.state == 'active'), isEmpty);
      expect((await d.repo.load())!.queueProvenance, everyElement(_manual));
    });

    test('8b: an unfenced caller cannot create a Wave at all', () async {
      final d = await signedInAs('user-a');
      await d.repo.replace(
        d
            .snapshot(wave: _wave('wave-x'))
            .copyWith(waveOwner: null, waveScopeGeneration: null),
      );

      expect(await d.waveRows(), isEmpty);
      expect((await d.repo.load())!.queueTrackIds, ['t1', 't2']);
    });
  });

  group('transaction edge cases', () {
    test('A: a failure before the Wave is written changes nothing', () async {
      var fail = false;
      final d = await signedInAs(
        'user-a',
        clock: () {
          if (fail) throw StateError('clock failed');
          return DateTime.utc(2026);
        },
      );
      await d.repo.replace(d.snapshot(wave: _wave('wave-a')));
      final before = await d.snapshotRows();

      fail = true;
      await expectLater(
        d.repo.replace(d.snapshot(wave: _wave('wave-b'))),
        throwsStateError,
      );

      expect(await d.snapshotRows(), before);
    });

    test(
      'C+J: a retry after the context ended keeps slot ids and queue',
      () async {
        late _Device d;
        var end = false;
        d = await signedInAs(
          'user-a',
          clock: () {
            if (end) d.scope.invalidate(); // same owner, new generation
            return DateTime.utc(2026);
          },
        );
        await d.repo.replace(d.snapshot(wave: _wave('wave-a')));

        end = true;
        await d.repo.replace(
          d.snapshot(wave: _wave('wave-b'), tracks: ['t3', 't1', 't2']),
        );

        final loaded = (await d.repo.load())!;
        expect(loaded.queueTrackIds, ['t3', 't1', 't2']);
        expect(loaded.queueItemIds, ['s1', 's2', 's3']);
        expect(loaded.currentQueueItemId, 's1');
        expect(loaded.queueProvenance, everyElement(_manual));
        expect(
          loaded.waveSession?.id,
          'wave-a',
          reason: 'a stale writer neither ends nor replaces the Wave',
        );
        expect(
          (await d.waveRows()).map((r) => r.id),
          isNot(contains('wave-b')),
          reason: 'the rolled back Wave left nothing behind',
        );
        final dangling = await d.db
            .customSelect('PRAGMA foreign_key_check')
            .get();
        expect(dangling, isEmpty);
      },
    );

    test(
      'E: an older generation queued ahead of a newer one never wins',
      () async {
        final d = await signedInAs('user-a');
        final older = d.snapshot(wave: _wave('wave-a'));

        // Both calls are issued before either transaction runs, in this order.
        final first = d.repo.replace(older);
        d.scope.switchTo(WaveOwner.account('user-b'));
        final newer = d.snapshot(wave: _wave('wave-b'), tracks: ['t2', 't3']);
        final second = d.repo.replace(newer);
        await Future.wait([first, second]);
        await pumpEventQueue();

        final rows = await d.waveRows();
        expect(rows.map((r) => r.id), ['wave-b']);
        expect(rows.single.ownerKey, 'account:user-b');
        final loaded = (await d.repo.load())!;
        expect(loaded.waveSession!.id, 'wave-b');
        expect(loaded.queueTrackIds, ['t2', 't3']);
      },
    );
  });

  group('10: queue-only writes', () {
    test('cannot bring an ended Wave back', () async {
      final d = await signedInAs('user-a');
      final wave = _wave('wave-a');
      await d.repo.replace(d.snapshot(wave: wave));
      await d.signOut();

      await d.repo.replace(d.snapshot());
      await d.repo.updatePlayback(d.snapshot());
      await d.repo.updatePlayback(
        d.snapshot().copyWith(waveSession: wave.recordPlayed('t1')),
      );

      expect((await d.repo.load())!.waveSession, isNull);
      expect((await d.waveRows()).where((r) => r.state == 'active'), isEmpty);
    });

    test('a fenced queue-only write ends the Wave of its own owner', () async {
      final d = await signedInAs('user-a');
      await d.repo.replace(d.snapshot(wave: _wave('wave-a')));

      await d.repo.replace(d.snapshot());

      expect((await d.repo.load())!.waveSession, isNull);
    });

    test('an unfenced queue-only write leaves Waves alone', () async {
      final d = await signedInAs('user-a');
      await d.repo.replace(d.snapshot(wave: _wave('wave-a')));

      await d.repo.replace(
        d.snapshot().copyWith(waveOwner: null, waveScopeGeneration: null),
      );

      expect((await d.repo.load())!.waveSession!.id, 'wave-a');
    });
  });

  group('11: offline restoration', () {
    test('a trusted session resumes its Wave without a request', () async {
      var d = await signedInAs('user-a');
      await d.repo.replace(d.snapshot(wave: _wave('wave-a')));
      await restart(d);
      final callsBefore = accounts.calls;

      accounts.hold = Completer<void>(); // /v1/me never answers: offline
      d = await open();
      await d.start();

      expect(d.scope.owner, WaveOwner.account('user-a'));
      expect((await d.restoreUseCase()())!.waveSession!.id, 'wave-a');
      expect(
        accounts.calls,
        lessThanOrEqualTo(callsBefore + 1),
        reason: 'only the background check, which is still waiting',
      );
    });

    test(
      'a signed-in session no account was confirmed for resumes nothing',
      () async {
        accounts.hold = Completer<void>(); // /v1/me never answers
        var d = await open();
        await d.start();
        await d.session.signIn(tokens());
        await pumpEventQueue();
        await restart(d);

        d = await open();
        await d.start();

        expect(d.scope.owner, isNull);
        await d.repo.replace(d.snapshot());
        expect((await d.repo.load())!.waveSession, isNull);
      },
    );
  });

  group('restart after the tokens changed, before the owner write', () {
    test('B\'s tokens replacing A\'s never expose A\'s Wave', () async {
      var d = await signedInAs('user-a');
      await d.repo.replace(d.snapshot(wave: _wave('wave-a')));
      await restart(d);

      // Process killed right after B's tokens were stored over A's: the
      // sign-in event never reached the coordinator, nothing else was written.
      tokenStore.tokens = tokens(access: 'a-user-b', refresh: 'r-user-b');
      accounts.id = 'user-b';
      accounts.hold = Completer<void>(); // offline

      d = await open();
      await d.start();

      expect(
        ownerStore.value,
        'user-a',
        reason: 'the old owner is still stored',
      );
      expect(d.scope.owner, isNull, reason: 'it is not B\'s proof');
      expect((await d.repo.load())!.waveSession, isNull);
      expect((await d.restoreUseCase()())!.waveSession, isNull);
    });

    test('a refreshed session of the same account stays trusted', () async {
      var d = await signedInAs('user-a');
      await d.repo.replace(d.snapshot(wave: _wave('wave-a')));
      d.session.bindRefresher(
        (_) async => tokens(access: 'fresh', refresh: 'rotated'),
      );
      await d.session.refreshAfterUnauthorized('a-user-a');
      await pumpEventQueue();
      expect(tokenStore.tokens!.refreshToken, 'rotated');
      await restart(d);

      accounts.hold = Completer<void>(); // offline
      d = await open();
      await d.start();

      expect(d.scope.owner, WaveOwner.account('user-a'));
      expect((await d.restoreUseCase()())!.waveSession!.id, 'wave-a');
    });
  });

  group('12-14: slots and atomicity', () {
    test('12-13: manual slots stay manual and slot ids survive', () async {
      var d = await signedInAs('user-a');
      await d.repo.replace(d.snapshot(wave: _wave('wave-a')));
      await restart(d);

      d = await open();
      await d.start();
      final loaded = (await d.repo.load())!;
      expect(loaded.queueItemIds, ['s1', 's2']);
      expect(loaded.currentQueueItemId, 's1');
      expect(loaded.queueProvenance, [
        const QueueEntryProvenance.wave('wave-a'),
        _manual,
      ]);

      final restored = (await d.restoreUseCase()())!;
      expect(restored.queueItemIds, ['s1', 's2']);
      await d.repo.replace(d.snapshot());
      final again = (await d.repo.load())!;
      expect(again.queueItemIds, ['s1', 's2']);
      expect(again.queueProvenance, everyElement(_manual));
    });

    test(
      '14: a failure in the queue + Wave transaction keeps the old state',
      () async {
        final d = await signedInAs('user-a');
        await d.repo.replace(d.snapshot(wave: _wave('wave-a')));
        final before = await d.snapshotRows();

        await expectLater(
          d.repo.replace(
            d.snapshot(wave: _wave('wave-b'), tracks: ['t1', 'missing-track']),
          ),
          throwsA(anything),
        );

        expect(await d.snapshotRows(), before);
        expect((await d.repo.load())!.waveSession!.id, 'wave-a');
      },
    );

    test('a slot cannot name a Wave of another owner', () async {
      final d = await signedInAs('user-a');
      await d.repo.replace(d.snapshot(wave: _wave('wave-a')));
      d.scope.bind(WaveOwner.account('user-b'));

      await expectLater(
        d.repo.replace(
          d.snapshot(
            provenance: [const QueueEntryProvenance.wave('wave-a'), _manual],
          ),
        ),
        throwsA(anything),
      );
    });
  });

  group('storage rules', () {
    test('an owner never changes', () async {
      final d = await signedInAs('user-a');
      await d.repo.replace(d.snapshot(wave: _wave('wave-a')));

      await expectLater(
        d.db.customStatement(
          "UPDATE wave_session_table SET owner_key = 'account:user-b'",
        ),
        throwsA(anything),
      );
      await expectLater(
        d.db.customStatement("UPDATE wave_session_table SET owner_key = ''"),
        throwsA(anything),
      );
      expect((await d.waveRows()).single.ownerKey, 'account:user-a');
    });

    test('a Wave id of another owner is refused, not taken over', () async {
      final d = await signedInAs('user-a');
      await d.repo.replace(d.snapshot(wave: _wave('wave-a')));

      final saved = await d.db.transaction(
        () => WaveSessionStore(d.db).save(
          _wave('wave-a'),
          owner: WaveOwner.account('user-b'),
          createIfMissing: true,
          now: DateTime.utc(2026),
        ),
      );

      expect(saved, isFalse);
      expect((await d.waveRows()).single.ownerKey, 'account:user-a');
    });

    test('local and account owners are different scopes', () async {
      final d = await open();
      await d.start();
      expect(d.scope.owner, WaveOwner.local);
      await d.repo.replace(d.snapshot(wave: _wave('wave-local')));
      expect((await d.repo.load())!.waveSession!.id, 'wave-local');

      await d.signIn('user-a');

      expect(
        (await d.repo.load())!.waveSession,
        isNull,
        reason: 'a local Wave is not an account\'s',
      );
    });
  });

  group('15: migration', () {
    test('a populated v21 database gets owned Waves without data loss', () async {
      final legacy = AppDatabase(NativeDatabase(file));
      await legacy.customSelect('SELECT 1').get();
      await legacy.customStatement('DROP TABLE playback_queue_item_table');
      await legacy.customStatement('DROP TABLE wave_session_table');
      await legacy.customStatement('DROP TABLE wave_context_table');
      await legacy.customStatement('''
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
      for (final id in ['t1', 't2']) {
        await legacy.customStatement(
          "INSERT INTO track_table (id, title, source_type, source_uri, "
          "path_to_file) VALUES ('$id', '$id', 'localFile', '/$id.mp3', '$id.mp3')",
        );
      }
      await legacy.customStatement(
        "INSERT INTO playback_session_table (id, current_track_id, "
        "current_queue_item_id, current_queue_position, position_milliseconds, "
        "shuffle_enabled, loop_mode, updated_at) "
        "VALUES ('current', 't2', 'q2', 1, 5000, 0, 'off', 1700000000)",
      );
      await legacy.customStatement(
        "INSERT INTO playback_queue_item_table (session_id, queue_item_id, "
        "track_id, position) VALUES ('current', 'q1', 't1', 0), "
        "('current', 'q2', 't2', 1)",
      );
      await legacy.customStatement('PRAGMA user_version = 21');
      await legacy.close();

      final d = await open();
      await d.start();
      final loaded = (await d.repo.load())!;

      expect(loaded.queueItemIds, ['q1', 'q2']);
      expect(loaded.currentQueueItemId, 'q2');
      expect(loaded.position, const Duration(seconds: 5));
      expect(loaded.queueProvenance, everyElement(_manual));
      expect(loaded.waveSession, isNull);
      final columns = await d.db
          .customSelect("PRAGMA table_info('wave_session_table')")
          .get();
      expect(columns.map((c) => c.read<String>('name')), contains('owner_key'));
      expect(
        columns
            .firstWhere((c) => c.read<String>('name') == 'owner_key')
            .read<int>('notnull'),
        1,
        reason: 'ownership is never optional',
      );
      final context = await d.db
          .customSelect("PRAGMA table_info('wave_context_table')")
          .get();
      final notNull = {
        for (final c in context) c.read<String>('name'): c.read<int>('notnull'),
      };
      expect(notNull['owner_key'], 1);
      expect(notNull['session_mark'], 0, reason: 'only accounts carry a mark');
      final triggers = await d.db
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type = 'trigger' "
            "AND name = 'wave_session_owner_immutable'",
          )
          .get();
      expect(triggers, hasLength(1), reason: 'the upgrade path has the guard');
      expect(await d.waveRows(), isEmpty, reason: 'no owner is inferred');
      expect(
        (await d.db.select(d.db.waveContextTable).get()).map((r) => r.ownerKey),
        ['local'],
        reason: 'only the signed-out device is trusted',
      );
      expect(
        await d.db.customSelect('PRAGMA foreign_key_check').get(),
        isEmpty,
      );
    });
  });
}

const _manual = QueueEntryProvenance.manual();

WaveSession _wave(String id) => WaveSession.startTrack(
  id: id,
  trackId: 't1',
  startedAt: DateTime.utc(2026),
);

/// One run of the app.
class _Device {
  _Device._({
    required this.db,
    required this.scope,
    required this.session,
    required this.local,
    required this.repo,
    required this.coordinator,
    required this.accounts,
  });

  final AppDatabase db;
  final WaveScope scope;
  final AuthSession session;
  final _Store local;
  final PlaybackSessionRepositoryImpl repo;
  final CloudSyncCoordinator coordinator;
  final _Accounts accounts;

  static Future<_Device> open({
    required File file,
    required MemoryTokenStore tokens,
    required _Owner owner,
    required _Accounts accounts,
    required bool failPurge,
    Completer<void>? purgeGate,
    DateTime Function()? clock,
  }) async {
    final db = AppDatabase(NativeDatabase(file));
    for (final id in ['t1', 't2', 't3']) {
      await db
          .into(db.trackTable)
          .insert(
            TrackTableCompanion.insert(
              id: id,
              title: id,
              sourceType: 'localFile',
              sourceUri: '/$id.mp3',
              pathToFile: Value('$id.mp3'),
            ),
            mode: InsertMode.insertOrIgnore,
          );
    }
    // Cloud is configured: whose Waves are usable waits for the session.
    final scope = WaveScope.pending();
    final session = AuthSession(store: tokens, now: () => fakeNow);
    final local = _Store(db, scope, fail: failPurge, gate: purgeGate);
    return _Device._(
      db: db,
      scope: scope,
      session: session,
      local: local,
      repo: PlaybackSessionRepositoryImpl(db, waveScope: scope, clock: clock),
      coordinator: CloudSyncCoordinator(
        session: session,
        configured: true,
        account: accounts,
        remote: _Remote(sync.page(const [])),
        local: local,
        owner: owner,
        cursorsFor: (_) => _Cursors(),
      ),
      accounts: accounts,
    );
  }

  Future<void> start() async {
    await coordinator.start();
    await pumpEventQueue();
  }

  Future<void> signIn(String accountId) async {
    accounts.id = accountId;
    await session.signIn(
      tokens(access: 'a-$accountId', refresh: 'r-$accountId'),
    );
    await pumpEventQueue();
    await coordinator.requestSync();
    await pumpEventQueue();
  }

  Future<void> signOut() async {
    await session.signOut();
    await pumpEventQueue();
  }

  /// A session the app would save now: it carries the context it was made in.
  PlaybackSession snapshot({
    WaveSession? wave,
    List<String> tracks = const ['t1', 't2'],
    List<QueueEntryProvenance>? provenance,
  }) => PlaybackSession(
    queueTrackIds: tracks,
    queueItemIds: [for (var i = 0; i < tracks.length; i++) 's${i + 1}'],
    currentTrackId: tracks.first,
    currentQueueItemId: 's1',
    currentQueuePosition: 0,
    queueProvenance:
        provenance ??
        (wave == null
            ? null
            : [
                QueueEntryProvenance.wave(wave.id),
                for (var i = 1; i < tracks.length; i++) _manual,
              ]),
    waveSession: wave,
    waveOwner: scope.owner,
    waveScopeGeneration: scope.generation,
    position: Duration.zero,
    shuffleEnabled: false,
    loopMode: PlaybackLoopMode.off,
    updatedAt: DateTime.utc(2026),
  );

  RestorePlaybackSessionUseCase restoreUseCase() =>
      RestorePlaybackSessionUseCase(
        sessions: repo,
        tracks: _DbTracks(db),
        waveScope: scope,
      );

  Future<List<WaveSessionTableData>> waveRows() =>
      db.select(db.waveSessionTable).get();

  Future<List<Object?>> snapshotRows() async => [
    ...(await db.select(db.playbackSessionTable).get()),
    ...(await db.select(db.playbackQueueItemTable).get()),
    ...(await waveRows()),
  ];

  Future<void> close() async {
    await coordinator.dispose();
    await session.dispose();
    await db.close();
  }
}

class _Store extends CloudLocalStore {
  _Store(super.db, WaveScope scope, {required this.fail, this.gate})
    : super(waveScope: scope);

  final bool fail;

  /// While set, a purge waits here.
  Completer<void>? gate;
  bool purgeEntered = false;

  @override
  Future<void> purgeCloudData() async {
    purgeEntered = true;
    await gate?.future;
    if (fail) throw StateError('disk I/O error');
    return super.purgeCloudData();
  }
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

/// `/v1/me`: answers with [id], or never when [hold] is set (offline).
class _Accounts extends Fake implements CloudAccountRepository {
  String id = 'user-a';
  int calls = 0;
  Completer<void>? hold;

  @override
  Future<CloudUser> me() async {
    calls++;
    await hold?.future;
    return CloudUser(id: id, email: '$id@example.com', createdAt: fakeNow);
  }
}

class _Remote implements CloudSyncRepository {
  _Remote(this.page);
  final SyncPage page;
  @override
  Future<SyncPage> pull({String? cursor, int? limit}) async => page;
}

class _DbTracks implements TrackRepository {
  _DbTracks(this.database);

  final AppDatabase database;

  @override
  Future<List<Track>> getTracksByIds(List<String> ids) async {
    final rows = await (database.select(
      database.trackTable,
    )..where((t) => t.id.isIn(ids))).get();
    return [for (final row in rows) _track(row.id)];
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

Track _track(String id) => Track(
  id: id,
  title: id,
  artists: const [Artist(id: 'artist', name: 'Artist')],
  duration: const Duration(minutes: 3),
  source: Source(type: SourceType.localFile, originalUrl: '/music/$id.mp3'),
  addedAt: DateTime.utc(2026),
  filePath: '$id.mp3',
);
