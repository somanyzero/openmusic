import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/network/owlsonic/auth_session.dart';
import 'package:owlsonic/core/network/owlsonic/auth_token_store.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/cloud/auto_sync_service.dart';
import 'package:owlsonic/core/services/cloud/auto_sync_settings.dart';
import 'package:owlsonic/core/services/cloud/cloud_import_service.dart';
import 'package:owlsonic/core/services/cloud/cloud_playlist_sync.dart';
import 'package:owlsonic/core/services/cloud/device_storage_mode_store.dart';
import 'package:owlsonic/core/services/cloud/local_library_migration.dart';
import 'package:owlsonic/layers/domain/entities/cloud/auth_challenge.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_models.dart';
import 'package:owlsonic/layers/domain/repositories/cloud_repositories.dart';
import 'package:owlsonic/layers/presentation/features/account/bloc/cloud_account_cubit.dart';
import 'package:owlsonic/layers/presentation/features/account/ui/cloud_account_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/ux_harness.dart';

class _MemoryTokenStore implements AuthTokenStore {
  AuthTokens? _tokens;

  @override
  Future<AuthTokens?> read() async => _tokens;

  @override
  Future<void> write(AuthTokens tokens) async => _tokens = tokens;

  @override
  Future<void> clear() async => _tokens = null;
}

class _UnmeteredNetwork implements NetworkProbe {
  final _changes = StreamController<void>.broadcast();

  @override
  Future<bool> isUnmetered() async => true;

  @override
  Stream<void> get changes => _changes.stream;

  Future<void> dispose() => _changes.close();
}

CloudImportSource _source(String id, String title) => CloudImportSource(
  key: id,
  audioPath: '/music/$id.mp3',
  title: title,
  sourceTrackId: id,
);

AuthTokens _tokens() => AuthTokens(
  accessToken: 'tok',
  refreshToken: 'ref',
  accessExpiresAt: DateTime.now().add(const Duration(hours: 1)),
  refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
);

class _FakeMigration extends Fake implements LocalLibraryMigration {
  _FakeMigration(this._candidates);

  final List<CloudImportSource> _candidates;
  int uploadCalls = 0;
  int runCalls = 0;

  @override
  bool get available => true;

  @override
  Future<List<CloudImportSource>> candidates() async => _candidates;

  @override
  Future<void> uploadWaiting() async {
    uploadCalls++;
  }

  @override
  Future<MigrationProgress> run({
    void Function(MigrationProgress progress)? onProgress,
  }) async {
    runCalls++;
    final done = MigrationProgress(
      total: _candidates.length,
      done: _candidates.length,
      failed: 0,
    );
    onProgress?.call(done);
    return done;
  }
}

class _FakePlaylistSync extends Fake implements CloudPlaylistSync {
  _FakePlaylistSync({this.hasLocal = false});

  bool hasLocal;
  int reconcileCalls = 0;

  @override
  Future<bool> hasLocalOnlyPlaylists() async => hasLocal;

  @override
  Future<void> reconcile() async {
    reconcileCalls++;
  }
}

class _FakeAuthRepo extends Fake implements CloudAuthRepository {
  @override
  Future<PendingVerification?> pendingVerification() async => null;
}

class _FakeAccountRepo extends Fake implements CloudAccountRepository {
  @override
  Future<CloudUser> me() async => CloudUser(
    id: 'acc-1',
    email: 'user@example.com',
    createdAt: DateTime.utc(2026, 1, 1),
  );

  @override
  Future<StorageUsage> usage() async => const StorageUsage(
    usedBytes: 1024,
    limitBytes: 1024 * 1024,
    remainingBytes: 1024 * 1024 - 1024,
    unlimited: false,
    overLimit: false,
  );

  @override
  Future<List<CloudDevice>> devices() async => const [];
}

class _MemoryStorageModeStore extends DeviceStorageModeStore {
  DeviceStorageMode _mode = DeviceStorageMode.stream;

  @override
  Future<DeviceStorageMode> load() async => _mode;

  @override
  Future<void> save(DeviceStorageMode mode) async {
    _mode = mode;
  }
}

void main() {
  useTestLocalization();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('LocalLibrarySyncConsentStore & AutoSyncService gating', () {
    test(
      'decisions are isolated per account and persist across reloads',
      () async {
        final prefs = await SharedPreferences.getInstance();
        final store = LocalLibrarySyncConsentStore(prefs: prefs);

        expect(store.decisionFor('acc-a'), LocalLibrarySyncDecision.undecided);
        await store.setDecision('acc-a', LocalLibrarySyncDecision.allowed);
        expect(store.decisionFor('acc-a'), LocalLibrarySyncDecision.allowed);
        expect(store.decisionFor('acc-b'), LocalLibrarySyncDecision.undecided);

        final reloaded = LocalLibrarySyncConsentStore(prefs: prefs);
        expect(reloaded.decisionFor('acc-a'), LocalLibrarySyncDecision.allowed);
        expect(
          reloaded.decisionFor('acc-b'),
          LocalLibrarySyncDecision.undecided,
        );
      },
    );

    test(
      'holds upload when pre-existing local music exists until user allows',
      () async {
        final prefs = await SharedPreferences.getInstance();
        final consent = LocalLibrarySyncConsentStore(prefs: prefs);
        final session = AuthSession(store: _MemoryTokenStore());
        await session.signIn(_tokens());
        final scope = AccountScope()..change('acc-a');
        final network = _UnmeteredNetwork();
        addTearDown(network.dispose);
        final settings = AutoSyncSettings();
        final policy = AutoSyncPolicy(settings: settings, network: network);
        final tracks = _FakeMigration([_source('t1', 'Existing Local Song')]);
        final playlists = _FakePlaylistSync();

        final service = AutoSyncService(
          session: session,
          policy: policy,
          tracks: tracks,
          playlists: playlists,
          configured: true,
          scope: scope,
          consent: consent,
        )..start();
        addTearDown(service.dispose);

        await service.run();
        expect(tracks.uploadCalls, 0);
        expect(playlists.reconcileCalls, 0);
        expect(
          consent.decisionFor('acc-a'),
          LocalLibrarySyncDecision.undecided,
        );

        // User allows syncing local library -> AutoSyncService triggers upload.
        await consent.setDecision('acc-a', LocalLibrarySyncDecision.allowed);
        await pumpEventQueue();
        expect(tracks.uploadCalls, 1);
        expect(playlists.reconcileCalls, 1);
      },
    );

    test(
      'auto-allows on a clean device with no pre-existing local tracks or playlists',
      () async {
        final prefs = await SharedPreferences.getInstance();
        final consent = LocalLibrarySyncConsentStore(prefs: prefs);
        final session = AuthSession(store: _MemoryTokenStore());
        await session.signIn(_tokens());
        final scope = AccountScope()..change('acc-clean');
        final network = _UnmeteredNetwork();
        addTearDown(network.dispose);
        final service = AutoSyncService(
          session: session,
          policy: AutoSyncPolicy(
            settings: AutoSyncSettings(),
            network: network,
          ),
          tracks: _FakeMigration(const []),
          playlists: _FakePlaylistSync(hasLocal: false),
          configured: true,
          scope: scope,
          consent: consent,
        );
        addTearDown(service.dispose);

        await service.run();
        expect(
          consent.decisionFor('acc-clean'),
          LocalLibrarySyncDecision.allowed,
        );
      },
    );

    test(
      'declined decision permanently skips auto-upload for that account',
      () async {
        final prefs = await SharedPreferences.getInstance();
        final consent = LocalLibrarySyncConsentStore(prefs: prefs);
        await consent.setDecision('acc-a', LocalLibrarySyncDecision.declined);
        final session = AuthSession(store: _MemoryTokenStore());
        await session.signIn(_tokens());
        final scope = AccountScope()..change('acc-a');
        final network = _UnmeteredNetwork();
        addTearDown(network.dispose);
        final tracks = _FakeMigration([_source('t1', 'Local Only')]);
        final playlists = _FakePlaylistSync(hasLocal: true);
        final service = AutoSyncService(
          session: session,
          policy: AutoSyncPolicy(
            settings: AutoSyncSettings(),
            network: network,
          ),
          tracks: tracks,
          playlists: playlists,
          configured: true,
          scope: scope,
          consent: consent,
        );
        addTearDown(service.dispose);

        await service.run();
        expect(tracks.uploadCalls, 0);
        expect(playlists.reconcileCalls, 0);
      },
    );
  });

  group('CloudAccountScreen local library sync consent prompt', () {
    Future<(CloudAccountCubit, LocalLibrarySyncConsentStore)> buildCubit({
      required List<CloudImportSource> localTracks,
    }) async {
      final prefs = await SharedPreferences.getInstance();
      final consent = LocalLibrarySyncConsentStore(prefs: prefs);
      final session = AuthSession(store: _MemoryTokenStore());
      await session.signIn(_tokens());
      final scope = AccountScope()..change('acc-1');
      final cubit = CloudAccountCubit(
        session: session,
        configured: true,
        auth: _FakeAuthRepo(),
        account: _FakeAccountRepo(),
        storageMode: _MemoryStorageModeStore(),
        migration: _FakeMigration(localTracks),
        playlistSync: _FakePlaylistSync(),
        scope: scope,
        localSyncConsent: consent,
      );
      await cubit.initialize();
      await cubit.refreshMigration();
      return (cubit, consent);
    }

    testWidgets('shows prompt card and persists Allow decision', (
      tester,
    ) async {
      final (cubit, consent) = await buildCubit(
        localTracks: [_source('t1', 'One'), _source('t2', 'Two')],
      );
      addTearDown(cubit.close);

      await pumpApp(
        tester,
        providers: [BlocProvider<CloudAccountCubit>.value(value: cubit)],
        home: const CloudAccountScreen(),
      );

      expect(
        find.byKey(const ValueKey('cloud-local-sync-consent-card')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('cloud-local-sync-allow')));
      await tester.pumpAndSettle();

      expect(consent.decisionFor('acc-1'), LocalLibrarySyncDecision.allowed);
      expect(
        find.byKey(const ValueKey('cloud-local-sync-consent-card')),
        findsNothing,
      );
    });

    testWidgets('persists Keep Local (declined) decision when user declines', (
      tester,
    ) async {
      final (cubit, consent) = await buildCubit(
        localTracks: [_source('t1', 'One')],
      );
      addTearDown(cubit.close);

      await pumpApp(
        tester,
        providers: [BlocProvider<CloudAccountCubit>.value(value: cubit)],
        home: const CloudAccountScreen(),
      );

      expect(
        find.byKey(const ValueKey('cloud-local-sync-consent-card')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('cloud-local-sync-decline')));
      await tester.pumpAndSettle();

      expect(consent.decisionFor('acc-1'), LocalLibrarySyncDecision.declined);
      expect(
        find.byKey(const ValueKey('cloud-local-sync-consent-card')),
        findsNothing,
      );
    });
  });
}
