import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:owlsonic/core/bootstrap/app_bootstrap.dart';
import 'package:owlsonic/core/network/owlsonic/auth_session.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/cloud/cloud_sync_coordinator.dart';
import 'package:owlsonic/core/services/cloud/sync_engine.dart';
import 'package:owlsonic/core/services/discovery/new_releases_service.dart';
import 'package:owlsonic/core/services/workspace/account_workspace_controller.dart';
import 'package:owlsonic/core/services/workspace/workspace_id.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/shared_playable/shared_playable_snapshot_store.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_models.dart';
import 'package:owlsonic/layers/domain/entities/track_like_level.dart';
import 'package:owlsonic/layers/domain/repositories/cloud_repositories.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_owlsonic_backend.dart';

class _MemOwnerStore implements CloudAccountOwnerStore {
  String? value;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String? accountId) async => value = accountId;
}

class _MemCursorStore implements SyncCursorStore {
  String? value;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String cursor) async => value = cursor;
  @override
  Future<void> clear() async => value = null;
}

class _MemViewStore implements SyncViewStore {
  String? value;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String view) async => value = view;
}

class _MemSnapshotPendingStore implements SyncSnapshotPendingStore {
  bool value = false;
  @override
  Future<bool> read() async => value;
  @override
  Future<void> write(bool pending) async => value = pending;
  @override
  Future<void> clear() async => value = false;
}

class _FakeAccountRepository implements CloudAccountRepository {
  String activeUserId = 'acc_a';

  @override
  Future<CloudUser> me() async => CloudUser(
    id: activeUserId,
    email: '$activeUserId@owlsonic.test',
    createdAt: DateTime.utc(2026, 1, 1),
  );

  @override
  Future<StorageUsage> usage() => throw UnimplementedError();

  @override
  Future<List<CloudDevice>> devices() => throw UnimplementedError();

  @override
  Future<void> revokeDevice(String deviceId) => throw UnimplementedError();

  @override
  Future<String> deleteAccount({required String password}) async =>
      'deletion_pending';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('WorkspaceDatabaseFiles legacy migration', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('owl_ws_mig_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test(
      'archives mixed legacy owlsonic_database.sqlite to .v1.bak when cloud was used',
      () async {
        final legacy = File(p.join(tempDir.path, 'owlsonic_database.sqlite'));
        await legacy.writeAsString('mixed-data');

        final files = WorkspaceDatabaseFiles(
          supportDirectory: () async => tempDir,
        );
        await files.migrateLegacyIfNeeded(hasCloudOwnerOrSession: true);

        expect(await legacy.exists(), isFalse);
        expect(
          await File(p.join(tempDir.path, 'owlsonic_database.v1.bak')).exists(),
          isTrue,
        );
        expect(await files.exists(const WorkspaceId.guest()), isFalse);
      },
    );

    test(
      'moves legacy owlsonic_database.sqlite to owlsonic_guest.sqlite for pure offline users',
      () async {
        final legacy = File(p.join(tempDir.path, 'owlsonic_database.sqlite'));
        await legacy.writeAsString('offline-only-data');

        final files = WorkspaceDatabaseFiles(
          supportDirectory: () async => tempDir,
        );
        await files.migrateLegacyIfNeeded(hasCloudOwnerOrSession: false);

        expect(await legacy.exists(), isFalse);
        expect(await files.exists(const WorkspaceId.guest()), isTrue);
      },
    );
  });

  group('Per-account SQLite isolation (Account A <-> Guest <-> Account B)', () {
    late Directory tempDir;
    late GetIt scopedGetIt;
    late AuthSession session;
    late _FakeAccountRepository accountRepo;
    late _MemOwnerStore ownerStore;
    late AccountScope accountScope;
    late WorkspaceDatabaseFiles dbFiles;
    late AccountWorkspaceController controller;
    final cursors = <String, _MemCursorStore>{};
    final views = <String, _MemViewStore>{};
    final snapshots = <String, _MemSnapshotPendingStore>{};

    Future<void> insertAccountFixture({
      required AppDatabase db,
      required String prefix,
      required String playlistName,
    }) async {
      final now = DateTime.utc(2026, 12, 1);
      await db.into(db.trackTable).insert(
        TrackTableCompanion.insert(
          id: '${prefix}_local',
          title: '$prefix Local Song',
          durationMs: const Value(180000),
          sourceType: 'localFile',
          sourceUri: '/music/$prefix.m4a',
          pathToFile: Value('$prefix.m4a'),
          likeLevel: Value(TrackLikeLevel.masterpiece.value),
          addedAt: Value(now),
        ),
      );
      await db.into(db.trackTable).insert(
        TrackTableCompanion.insert(
          id: '${prefix}_sc',
          title: '$prefix SoundCloud Song',
          durationMs: const Value(200000),
          sourceType: 'soundcloud',
          sourceUri: 'https://soundcloud.com/$prefix/song',
          addedAt: Value(now),
        ),
      );
      await db.into(db.trackTable).insert(
        TrackTableCompanion.insert(
          id: '${prefix}_cloud',
          title: '$prefix Cloud Song',
          durationMs: const Value(210000),
          sourceType: 'owlsonic',
          sourceUri: 'owlsonic:$prefix',
          addedAt: Value(now),
        ),
      );
      await db.into(db.playlistTable).insert(
        PlaylistTableCompanion.insert(
          id: '${prefix}_pl_local',
          name: playlistName,
          createdAt: now,
        ),
      );
      await db.into(db.playlistTable).insert(
        PlaylistTableCompanion.insert(
          id: 'soundcloud:artist:$prefix',
          name: '$prefix Artist Playlist',
          createdAt: now,
        ),
      );
      await db.into(db.listeningEventTable).insert(
        ListeningEventTableCompanion.insert(
          id: '${prefix}_evt_1',
          trackId: '${prefix}_local',
          type: 'completed',
          occurredAt: now,
          listenedMs: const Value(180000),
        ),
      );
      await db.into(db.playbackSessionTable).insert(
        PlaybackSessionTableCompanion.insert(
          id: '${prefix}_session',
          currentQueuePosition: 0,
          positionMilliseconds: 0,
          shuffleEnabled: false,
          loopMode: 'off',
          updatedAt: now,
        ),
      );
      await db.into(db.playbackQueueItemTable).insert(
        PlaybackQueueItemTableCompanion.insert(
          sessionId: '${prefix}_session',
          position: 0,
          queueItemId: '${prefix}_q1',
          trackId: Value('${prefix}_local'),
        ),
      );
    }

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('owl_acc_iso_');
      scopedGetIt = GetIt.asNewInstance();
      final fakeCloud = FakeCloud();
      session = fakeCloud.session;
      accountRepo = _FakeAccountRepository();
      ownerStore = _MemOwnerStore();
      accountScope = AccountScope();
      dbFiles = WorkspaceDatabaseFiles(supportDirectory: () async => tempDir);

      controller = AccountWorkspaceController(
        configured: true,
        authSession: session,
        accountRepository: accountRepo,
        ownerStore: ownerStore,
        accountScope: accountScope,
        dbFiles: dbFiles,
        mountWorkspaceScope: (ws) async {
          scopedGetIt.pushNewScope(scopeName: 'workspace:${ws.key}');
          final file = await dbFiles.sqliteFile(ws);
          final db = AppDatabase(NativeDatabase(file));
          scopedGetIt.registerSingleton<WorkspaceId>(ws);
          scopedGetIt.registerSingleton<AppDatabase>(
            db,
            dispose: (d) => d.close(),
          );
        },
        unmountWorkspaceScope: () async {
          if (scopedGetIt.currentScopeName?.startsWith('workspace:') == true) {
            await scopedGetIt.popScope();
          }
        },
        createBootstrap: () => AppBootstrap(
          scopedGetIt,
          cleanupPendingOverride: () async {},
          recoverCheckpointOverride: () async {},
          startWorkersOverride: () async {},
        ),
        cursorsFor: (id) => cursors.putIfAbsent(id, _MemCursorStore.new),
        viewsFor: (id) => views.putIfAbsent(id, _MemViewStore.new),
        snapshotPendingFor: (id) =>
            snapshots.putIfAbsent(id, _MemSnapshotPendingStore.new),
      );
      await controller.initialize();
    });

    tearDown(() async {
      await controller.dispose();
      await scopedGetIt.reset();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test(
      'tracks, playlists, likes, history, and queue never leak across Account A, Guest, and Account B, and Account A restores instantly',
      () async {
        expect(controller.currentWorkspace, const WorkspaceId.guest());

        // 1. Sign into Account A
        accountRepo.activeUserId = 'acc_a';
        await session.signIn(tokens(access: 'tok_a', refresh: 'ref_a'));
        await controller.flushPendingTransitions();

        expect(controller.currentWorkspace, WorkspaceId.account('acc_a'));
        expect(accountScope.ownerKey, 'acc_a');

        final dbA1 = scopedGetIt<AppDatabase>();
        await insertAccountFixture(
          db: dbA1,
          prefix: 'acc_a',
          playlistName: 'Radiohead',
        );
        await cursors['acc_a']?.write('cursor_a_42');

        expect((await dbA1.select(dbA1.trackTable).get()).length, 3);
        expect((await dbA1.select(dbA1.playlistTable).get()).length, 2);
        expect((await dbA1.select(dbA1.listeningEventTable).get()).length, 1);
        expect(
          (await dbA1.select(dbA1.playbackQueueItemTable).get()).length,
          1,
        );

        // 2. Sign out -> Guest workspace must be 100% empty!
        await session.signOut();
        await controller.flushPendingTransitions();

        expect(controller.currentWorkspace, const WorkspaceId.guest());
        expect(accountScope.ownerKey, isNull);

        final dbGuest = scopedGetIt<AppDatabase>();
        expect(await dbGuest.select(dbGuest.trackTable).get(), isEmpty);
        expect(await dbGuest.select(dbGuest.playlistTable).get(), isEmpty);
        expect(
          await dbGuest.select(dbGuest.listeningEventTable).get(),
          isEmpty,
        );
        expect(
          await dbGuest.select(dbGuest.playbackQueueItemTable).get(),
          isEmpty,
        );
        // Account A's sync cursor is preserved on disk for instant return!
        expect(await cursors['acc_a']!.read(), 'cursor_a_42');

        // 3. Sign into Account B -> must see ZERO data from Account A!
        accountRepo.activeUserId = 'acc_b';
        await session.signIn(tokens(access: 'tok_b', refresh: 'ref_b'));
        await controller.flushPendingTransitions();

        expect(controller.currentWorkspace, WorkspaceId.account('acc_b'));
        expect(accountScope.ownerKey, 'acc_b');

        final dbB = scopedGetIt<AppDatabase>();
        expect(await dbB.select(dbB.trackTable).get(), isEmpty);
        expect(await dbB.select(dbB.playlistTable).get(), isEmpty);
        expect(await dbB.select(dbB.listeningEventTable).get(), isEmpty);
        expect(await dbB.select(dbB.playbackQueueItemTable).get(), isEmpty);

        // Populate Account B with its own music
        await insertAccountFixture(
          db: dbB,
          prefix: 'acc_b',
          playlistName: 'Account B Exclusive',
        );
        expect((await dbB.select(dbB.trackTable).get()).length, 3);

        // 4. Switch directly from Account B back to Account A!
        accountRepo.activeUserId = 'acc_a';
        await session.signIn(tokens(access: 'tok_a2', refresh: 'ref_a2'));
        await controller.flushPendingTransitions();

        expect(controller.currentWorkspace, WorkspaceId.account('acc_a'));
        expect(accountScope.ownerKey, 'acc_a');

        final dbA2 = scopedGetIt<AppDatabase>();
        final tracksA = await dbA2.select(dbA2.trackTable).get();
        final playlistsA = await dbA2.select(dbA2.playlistTable).get();
        expect(tracksA.map((t) => t.id).toSet(), {
          'acc_a_local',
          'acc_a_sc',
          'acc_a_cloud',
        });
        expect(
          tracksA.firstWhere((t) => t.id == 'acc_a_local').likeLevel,
          TrackLikeLevel.masterpiece.value,
        );
        expect(playlistsA.map((p) => p.name).toSet(), {
          'Radiohead',
          'acc_a Artist Playlist',
        });
        expect((await dbA2.select(dbA2.listeningEventTable).get()).length, 1);
        expect(
          (await dbA2.select(dbA2.playbackQueueItemTable).get()).length,
          1,
        );

        // 5. Delete Account A -> switches to Guest and deletes acc_a SQLite file!
        controller.markCurrentAccountForDeletion();
        await session.signOut();
        await controller.flushPendingTransitions();

        expect(controller.currentWorkspace, const WorkspaceId.guest());
        expect(await dbFiles.exists(WorkspaceId.account('acc_a')), isFalse);
        expect(await dbFiles.exists(WorkspaceId.account('acc_b')), isTrue);
      },
    );
  });

  test('NewReleasesService scopes cached releases per workspaceKey', () async {
    SharedPreferences.setMockInitialValues({
      'home.new_releases.v1.account:acc_a': jsonEncode([
        {
          'id': '1',
          'title': 'GTA VI',
          'artistName': 'Big Baby Tape',
          'fromYourArtist': true,
        },
      ]),
    });
    final prefs = await SharedPreferences.getInstance();
    final dummyDb = AppDatabase(NativeDatabase.memory());
    addTearDown(dummyDb.close);
    final snapshots = SharedPlayableSnapshotStore(dummyDb);

    final serviceA = NewReleasesService(
      prefs: prefs,
      snapshots: snapshots,
      workspaceKey: 'account:acc_a',
    );
    final serviceB = NewReleasesService(
      prefs: prefs,
      snapshots: snapshots,
      workspaceKey: 'account:acc_b',
    );

    expect(serviceA.peekCached()?.single.artistName, 'Big Baby Tape');
    expect(serviceB.peekCached(), isNull);
  });
}
