import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:owlsonic/core/bootstrap/app_bootstrap.dart';
import 'package:owlsonic/core/network/owlsonic/auth_session.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/cloud/cloud_sync_coordinator.dart';
import 'package:owlsonic/core/services/cloud/sync_engine.dart';
import 'package:owlsonic/core/services/workspace/workspace_id.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/domain/repositories/cloud_repositories.dart';

class AccountWorkspaceState {
  const AccountWorkspaceState({
    required this.workspaceId,
    required this.generation,
    required this.isSwitching,
  });

  final WorkspaceId workspaceId;
  final int generation;
  final bool isSwitching;

  AccountWorkspaceState copyWith({
    WorkspaceId? workspaceId,
    int? generation,
    bool? isSwitching,
  }) => AccountWorkspaceState(
    workspaceId: workspaceId ?? this.workspaceId,
    generation: generation ?? this.generation,
    isSwitching: isSwitching ?? this.isSwitching,
  );
}

/// Coordinates per-account SQLite database isolation (`owlsonic_guest.sqlite`
/// vs `owlsonic_account_<accountId>.sqlite`) across the process lifetime.
class AccountWorkspaceController {
  AccountWorkspaceController({
    required this.configured,
    required this.authSession,
    required this.accountRepository,
    required this.ownerStore,
    required this.accountScope,
    required this.dbFiles,
    required this.mountWorkspaceScope,
    required this.unmountWorkspaceScope,
    required this.createBootstrap,
    required this.cursorsFor,
    required this.viewsFor,
    required this.snapshotPendingFor,
    this.onBeforeSwitch,
    this.onSignedOutCaches,
    this.onResetNavigation,
    Stream<void>? networkChanges,
  }) : _networkChanges = networkChanges;

  final bool configured;
  final AuthSession authSession;
  final CloudAccountRepository accountRepository;
  final CloudAccountOwnerStore ownerStore;
  final AccountScope accountScope;
  final WorkspaceDatabaseFiles dbFiles;

  final Future<void> Function(WorkspaceId workspaceId) mountWorkspaceScope;
  final Future<void> Function() unmountWorkspaceScope;
  final AppBootstrap Function() createBootstrap;

  final SyncCursorStore Function(String accountId) cursorsFor;
  final SyncViewStore Function(String accountId) viewsFor;
  final SyncSnapshotPendingStore Function(String accountId) snapshotPendingFor;

  final Future<void> Function()? onBeforeSwitch;
  final Future<void> Function()? onSignedOutCaches;
  final VoidCallback? onResetNavigation;
  final Stream<void>? _networkChanges;

  final ValueNotifier<AccountWorkspaceState> state = ValueNotifier(
    const AccountWorkspaceState(
      workspaceId: WorkspaceId.guest(),
      generation: 0,
      isSwitching: false,
    ),
  );

  AppBootstrap? _bootstrap;
  bool _deferredStarted = false;
  StreamSubscription<AuthStatus>? _authSub;
  StreamSubscription<void>? _netSub;
  Future<void> _serial = Future.value();
  String? _pendingDeleteAccountId;
  bool _disposed = false;

  WorkspaceId get currentWorkspace => state.value.workspaceId;

  /// Records that the currently active account is being permanently deleted so
  /// its SQLite file and sync cursors are removed as soon as sign-out closes it.
  void markCurrentAccountForDeletion() {
    final id = state.value.workspaceId.accountId;
    if (id != null && id.isNotEmpty) {
      _pendingDeleteAccountId = id;
    }
  }

  Future<void> initialize() async {
    if (configured) {
      try {
        await authSession.restore();
      } catch (error, stackTrace) {
        await AppLogger.warning(
          'AuthSession restore failed during workspace init',
          operation: 'workspace.init.restore',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }

    String? storedOwner;
    try {
      storedOwner = await ownerStore.read();
    } catch (_) {}

    await dbFiles.migrateLegacyIfNeeded(
      hasCloudOwnerOrSession:
          authSession.isSignedIn ||
          (storedOwner != null && storedOwner.trim().isNotEmpty),
    );

    final WorkspaceId initial;
    if (configured &&
        authSession.isSignedIn &&
        storedOwner != null &&
        storedOwner.trim().isNotEmpty) {
      initial = WorkspaceId.account(storedOwner.trim());
      accountScope.change(initial.accountId);
    } else {
      initial = const WorkspaceId.guest();
      accountScope.change(null);
    }

    await _prepareTargetDatabase(initial);
    await mountWorkspaceScope(initial);
    _bootstrap = createBootstrap();
    await _bootstrap!.run();

    state.value = AccountWorkspaceState(
      workspaceId: initial,
      generation: 1,
      isSwitching: false,
    );

    _authSub = authSession.changes.listen((_) => _enqueue(_reconcileAuth));
    _netSub = _networkChanges?.listen((_) {
      if (configured &&
          authSession.isSignedIn &&
          state.value.workspaceId.isGuest) {
        _enqueue(_reconcileAuth);
      }
    });

    if (configured && authSession.isSignedIn) {
      unawaited(_enqueue(_reconcileAuth));
    }
  }

  /// Invoked after the first UI frame; subsequent workspace switches start
  /// their new bootstrap workers automatically.
  Future<void> startDeferredWorkers() async {
    _deferredStarted = true;
    final active = _bootstrap;
    if (active != null) {
      await active.startDeferred();
    }
  }

  /// Explicitly waits for any queued auth/workspace transition (useful in tests).
  Future<void> flushPendingTransitions() async {
    await Future<void>.delayed(Duration.zero);
    while (true) {
      final current = _serial;
      await current;
      await Future<void>.delayed(Duration.zero);
      if (identical(_serial, current)) break;
    }
  }

  Future<void> _enqueue(Future<void> Function() task) {
    final next = _serial.then((_) async {
      if (_disposed) return;
      await task();
    }).catchError((Object error, StackTrace stackTrace) {
      unawaited(
        AppLogger.warning(
          'Account workspace transition failed',
          operation: 'workspace.transition',
          error: error,
          stackTrace: stackTrace,
        ),
      );
    });
    _serial = next;
    return next;
  }

  Future<void> _reconcileAuth() async {
    if (!configured) return;
    switch (authSession.status) {
      case AuthStatus.unknown:
        return;
      case AuthStatus.signedOut:
        final deletedAccountId = _pendingDeleteAccountId;
        _pendingDeleteAccountId = null;
        await ownerStore.write(null);
        accountScope.change(null);
        if (state.value.workspaceId != const WorkspaceId.guest() ||
            deletedAccountId != null) {
          await _switchWorkspace(
            const WorkspaceId.guest(),
            clearSignedOutCaches: true,
          );
        } else {
          await onSignedOutCaches?.call();
        }
        if (deletedAccountId != null) {
          await _wipeDeletedAccountArtifacts(deletedAccountId);
        }
      case AuthStatus.signedIn:
        final epoch = authSession.epoch;
        String? resolvedId;
        try {
          final me = await accountRepository.me();
          if (!authSession.isCurrent(epoch) || !authSession.isSignedIn) return;
          resolvedId = me.id.trim();
        } catch (error, stackTrace) {
          if (!authSession.isCurrent(epoch) || !authSession.isSignedIn) return;
          await AppLogger.warning(
            'Could not verify /v1/me during workspace reconciliation',
            operation: 'workspace.reconcile.me',
            error: error,
            stackTrace: stackTrace,
          );
          // Offline fallback only if we already persisted an owner for this session.
          resolvedId = (await ownerStore.read())?.trim();
        }
        if (resolvedId == null || resolvedId.isEmpty) return;
        if (!authSession.isCurrent(epoch) || !authSession.isSignedIn) return;

        await ownerStore.write(resolvedId);
        accountScope.change(resolvedId);
        final target = WorkspaceId.account(resolvedId);
        if (state.value.workspaceId != target) {
          await _switchWorkspace(target, clearSignedOutCaches: false);
        }
    }
  }

  Future<void> _switchWorkspace(
    WorkspaceId target, {
    required bool clearSignedOutCaches,
  }) async {
    if (_disposed) return;
    final previousWorkspace = state.value.workspaceId;
    final stopwatch = Stopwatch()..start();
    AppLogger.event(
      'workspace.switch_started',
      message: 'Switching workspace ${previousWorkspace.key} -> ${target.key}',
      fields: {'from': previousWorkspace.key, 'to': target.key},
    );

    // 1. Unmount BlocScope & active routes BEFORE closing the old AppDatabase
    //    so every widget/BLoC dispose runs cleanly against a live database.
    state.value = state.value.copyWith(isSwitching: true);
    await _waitUnmountFrame();

    var switched = false;
    try {
      // 2. Stop audio playback & background workers of the outgoing workspace.
      try {
        await onBeforeSwitch?.call();
      } catch (_) {}
      if (clearSignedOutCaches) {
        try {
          await onSignedOutCaches?.call();
        } catch (_) {}
      }

      final previousBootstrap = _bootstrap;
      _bootstrap = null;
      if (previousBootstrap != null) {
        try {
          await previousBootstrap.stop();
        } catch (_) {}
      }

      // 3. Pop outgoing GetIt workspace scope (closes outgoing AppDatabase).
      await unmountWorkspaceScope();

      // 4. Prepare & mount incoming workspace's isolated SQLite database.
      await _prepareTargetDatabase(target);
      await mountWorkspaceScope(target);

      final nextBootstrap = createBootstrap();
      _bootstrap = nextBootstrap;
      await nextBootstrap.run();

      // 5. Reset router to Home and mount fresh BlocScope bound to the new DB.
      onResetNavigation?.call();
      if (!_disposed) {
        state.value = AccountWorkspaceState(
          workspaceId: target,
          generation: state.value.generation + 1,
          isSwitching: false,
        );
      }
      switched = true;
      stopwatch.stop();
      AppLogger.event(
        'workspace.switch_completed',
        message: 'Switched workspace to ${target.key}',
        durationMs: stopwatch.elapsedMilliseconds,
        fields: {'from': previousWorkspace.key, 'to': target.key},
      );

      if (_deferredStarted && !_disposed) {
        unawaited(nextBootstrap.startDeferred());
      }
    } finally {
      if (!switched && !_disposed && state.value.isSwitching) {
        state.value = state.value.copyWith(
          generation: state.value.generation + 1,
          isSwitching: false,
        );
      }
    }
  }

  Future<void> _prepareTargetDatabase(WorkspaceId target) async {
    final accountId = target.accountId;
    if (accountId == null) return;

    final alreadyExists = await dbFiles.exists(target);
    await dbFiles.claimGuestForFirstAccountIfEligible(target);
    if (!alreadyExists) {
      // Brand-new SQLite file for this account: ensure sync starts from scratch
      // even if an older app version left a cursor in SharedPreferences.
      try {
        await cursorsFor(accountId).clear();
        await viewsFor(accountId).write('');
        await snapshotPendingFor(accountId).clear();
      } catch (_) {}
    }
  }

  Future<void> _wipeDeletedAccountArtifacts(String accountId) async {
    try {
      await cursorsFor(accountId).clear();
      await viewsFor(accountId).write('');
      await snapshotPendingFor(accountId).clear();
    } catch (_) {}
    await dbFiles.deleteWorkspaceDatabase(WorkspaceId.account(accountId));
  }

  Future<void> _waitUnmountFrame() async {
    final inFlutterTest =
        !kIsWeb && Platform.environment.containsKey('FLUTTER_TEST');
    if (inFlutterTest) {
      await Future<void>.delayed(Duration.zero);
      return;
    }
    try {
      // Wait for the next full frame commit so the outgoing MaterialApp.router
      // and BlocScope finish unmounting & disposing before popScope() closes DB.
      WidgetsBinding.instance.scheduleFrame();
      await WidgetsBinding.instance.endOfFrame.timeout(
        const Duration(milliseconds: 250),
        onTimeout: () {},
      );
      await Future<void>.delayed(Duration.zero);
    } catch (_) {
      await Future<void>.delayed(const Duration(milliseconds: 16));
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _authSub?.cancel();
    _authSub = null;
    await _netSub?.cancel();
    _netSub = null;
    final active = _bootstrap;
    _bootstrap = null;
    if (active != null) {
      await active.stop();
    }
    state.dispose();
  }
}
