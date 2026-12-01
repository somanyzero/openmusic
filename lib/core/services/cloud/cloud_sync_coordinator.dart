import 'dart:async';

import 'package:owlsonic/core/network/owlsonic/auth_session.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/core/services/cloud/sync_engine.dart';
import 'package:owlsonic/core/services/cloud/sync_view.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/core/telemetry/analytics_tracker.dart';
import 'package:owlsonic/layers/data/repositories/cloud_local_store.dart';
import 'package:owlsonic/layers/data/datasources/remote/owlsonic/owlsonic_sync_parser.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_models.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_sync_events.dart';
import 'package:owlsonic/layers/domain/repositories/cloud_repositories.dart';
import 'package:owlsonic/layers/domain/services/wave_scope.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Which account the cloud rows in the local database belong to.
abstract interface class CloudAccountOwnerStore {
  Future<String?> read();
  Future<void> write(String? accountId);
}

class SharedPreferencesCloudAccountOwnerStore
    implements CloudAccountOwnerStore {
  SharedPreferencesCloudAccountOwnerStore({SharedPreferencesAsync? preferences})
    : _preferences = preferences;

  static const key = 'owlsonic.cloud_account_id';
  SharedPreferencesAsync? _preferences;
  SharedPreferencesAsync get _instance =>
      _preferences ??= SharedPreferencesAsync();

  @override
  Future<String?> read() => _instance.getString(key);
  @override
  Future<void> write(String? accountId) => accountId == null
      ? _instance.remove(key)
      : _instance.setString(key, accountId);
}

/// Records whether a full snapshot bootstrap started for an account and has not
/// yet finished (`hasMore == false`). If the process stops mid-snapshot after
/// writing an intermediate page cursor, the next sync clears that cursor so the
/// full snapshot restarts from page 1 and sweeps deleted rows.
abstract interface class SyncSnapshotPendingStore {
  Future<bool> read();
  Future<void> write(bool pending);
  Future<void> clear();
}

class SharedPreferencesSyncSnapshotPendingStore
    implements SyncSnapshotPendingStore {
  SharedPreferencesSyncSnapshotPendingStore({
    required String accountId,
    SharedPreferencesAsync? preferences,
    Map<String, bool>? fallback,
  }) : key = 'owlsonic.sync_snapshot_pending.v1.$accountId',
       _preferences = preferences,
       _fallback = fallback ?? <String, bool>{};

  final String key;
  SharedPreferencesAsync? _preferences;
  final Map<String, bool> _fallback;
  SharedPreferencesAsync get _instance =>
      _preferences ??= SharedPreferencesAsync();

  @override
  Future<bool> read() async {
    try {
      return await _instance.getBool(key) ?? false;
    } catch (_) {
      return _fallback[key] ?? false;
    }
  }

  @override
  Future<void> write(bool pending) async {
    _fallback[key] = pending;
    try {
      if (pending) {
        await _instance.setBool(key, true);
      } else {
        await _instance.remove(key);
      }
    } catch (_) {}
  }

  @override
  Future<void> clear() => write(false);
}

class _MemorySyncSnapshotPendingStore implements SyncSnapshotPendingStore {
  _MemorySyncSnapshotPendingStore({
    required this.accountId,
    required Map<String, bool> store,
  }) : _store = store;

  final String accountId;
  final Map<String, bool> _store;

  @override
  Future<bool> read() async => _store[accountId] ?? false;

  @override
  Future<void> write(bool pending) async {
    _store[accountId] = pending;
  }

  @override
  Future<void> clear() async {
    _store.remove(accountId);
  }
}

enum CloudSyncPhase { idle, syncing, failed }

class CloudSyncStatus {
  const CloudSyncStatus({
    this.phase = CloudSyncPhase.idle,
    this.lastSyncedAt,
    this.lastErrorCode,
  });
  final CloudSyncPhase phase;
  final DateTime? lastSyncedAt;
  final String? lastErrorCode;
}

/// The one place that runs `GET /v1/sync`. Triggers (sign-in, launch, resume,
/// import, mutations, a modest foreground timer) only *request* a sync; runs
/// are serialised and coalesced, so widgets cannot cause sync storms.
///
/// Account isolation: cloud rows are tagged with the owning account. Signing
/// out, or a different account signing in, purges them (never files) and the
/// cursor is stored per account.
class CloudSyncCoordinator {
  CloudSyncCoordinator({
    required AuthSession session,
    AnalyticsTracker analytics = const NoopAnalyticsTracker(),
    required bool configured,
    required CloudAccountRepository account,
    required CloudSyncRepository remote,
    required CloudLocalStore local,
    required CloudAccountOwnerStore owner,
    required SyncCursorStore Function(String accountId) cursorsFor,
    SyncSupportEpochStore Function(String accountId)? epochsFor,
    SyncSnapshotPendingStore Function(String accountId)? snapshotPendingFor,
    void Function(String? ownerKey)? onOwnerChanged,
    SyncViewStore Function(String accountId)? viewsFor,
    SyncViewPolicy? viewPolicy,
    Future<void> Function()? prepare,
    int supportEpoch = OwlSonicSyncParser.supportEpoch,
    List<Future<void> Function()> afterSync = const [],
    List<Future<void> Function()> afterPurge = const [],
    this.pollInterval = const Duration(minutes: 3),
    this.autoRetryBaseDelay,
    Stream<void>? networkChanges,
    this.pageSize,
    this.isolatedAccountId,
  }) : _session = session,
       _analytics = analytics,
       _configured = configured,
       _account = account,
       _remote = remote,
       _local = local,
       _owner = owner,
       _cursorsFor = cursorsFor,
       _epochsFor = epochsFor,
       _snapshotPendingFor = snapshotPendingFor,
       _onOwnerChanged = onOwnerChanged,
       _viewsFor = viewsFor,
       _viewPolicy = viewPolicy,
       _prepare = prepare,
       _supportEpoch = supportEpoch,
       _afterSync = afterSync,
       _afterPurge = afterPurge,
       _networkChanges = networkChanges;

  final AuthSession _session;
  final AnalyticsTracker _analytics;
  int? _reportedFailureEpoch;
  final bool _configured;
  final String? isolatedAccountId;
  final CloudAccountRepository _account;
  final CloudSyncRepository _remote;
  final CloudLocalStore _local;
  final CloudAccountOwnerStore _owner;
  final SyncCursorStore Function(String accountId) _cursorsFor;
  final SyncSupportEpochStore Function(String accountId)? _epochsFor;
  final SyncSnapshotPendingStore Function(String accountId)?
  _snapshotPendingFor;
  final Map<String, bool> _snapshotPendingFallback = <String, bool>{};

  /// Tells account-bound work (playback lookups, contribution) who the
  /// confirmed account is; null on sign-out and while a new session is not
  /// confirmed by `/v1/me` yet.
  final void Function(String? ownerKey)? _onOwnerChanged;

  /// Remembers which sync view each account's cursor was issued under.
  final SyncViewStore Function(String accountId)? _viewsFor;
  final SyncViewPolicy? _viewPolicy;

  /// Runs before a pass (learns the server's capabilities, bounded).
  final Future<void> Function()? _prepare;
  final int _supportEpoch;
  final List<Future<void> Function()> _afterSync;

  /// Runs after cloud rows were purged (sign-out or another account), to
  /// remove audio files that belonged to them.
  final List<Future<void> Function()> _afterPurge;
  final Duration pollInterval;
  final Duration? autoRetryBaseDelay;
  final Stream<void>? _networkChanges;
  final int? pageSize;

  final _status = StreamController<CloudSyncStatus>.broadcast();
  CloudSyncStatus _current = const CloudSyncStatus();
  StreamSubscription<AuthStatus>? _authSubscription;
  StreamSubscription<void>? _networkSubscription;
  Timer? _poll;
  Timer? _retryTimer;
  int _retryAttempt = 0;
  bool _inForeground = true;
  Future<void>? _running;
  Future<void>? _purging;
  Future<void> _authSerial = Future.value();
  bool _started = false;
  bool _again = false;
  String? _accountId;
  int? _accountEpoch;
  int? _signedInEpoch;
  bool _restoring = false;
  String? _restoredOwner;
  int? _restoredEpoch;

  CloudSyncStatus get status => _current;

  /// Account of the current session as confirmed by `/v1/me` in this
  /// session; null while unknown or signed out.
  String? get verifiedAccountId =>
      _accountEpoch != null && _session.isCurrent(_accountEpoch!)
      ? _accountId
      : null;

  /// [verifiedAccountId], or before the first `/v1/me` of a restored session
  /// the owner persisted for it. Used to tag work (e.g. queued plays) so it is
  /// only ever sent for the account it was recorded under.
  String? get currentAccountId =>
      verifiedAccountId ??
      (_restoredEpoch != null && _session.isCurrent(_restoredEpoch!)
          ? _restoredOwner
          : null);
  Stream<CloudSyncStatus> get statusChanges => _status.stream;

  SyncSnapshotPendingStore _snapshotPendingStore(String accountId) =>
      _snapshotPendingFor?.call(accountId) ??
      _MemorySyncSnapshotPendingStore(
        accountId: accountId,
        store: _snapshotPendingFallback,
      );

  Future<void> start() async {
    if (!_configured) {
      _local.settleDeviceWaveScope(fallback: WaveOwner.local);
      return;
    }
    if (_started) return;
    _started = true;
    final bootEpoch = _session.epoch;
    try {
      try {
        await _session.restore();
      } catch (error, stackTrace) {
        await AppLogger.warning(
          'Session restore failed during startup',
          operation: 'owlsonic.sync.start',
          error: error,
          stackTrace: stackTrace,
        );
      }
      _authSubscription ??= _session.changes.listen(
        (status) => unawaited(_onAuth(status)),
      );
      _networkSubscription ??= _networkChanges?.listen((_) {
        if (_inForeground && _session.isSignedIn) {
          _retryAttempt = 0;
          unawaited(requestSync());
        }
      });
      if (_session.isSignedIn && _session.epoch == bootEpoch) {
        // The restore's own sign-in state is not a new sign-in (see _onAuth).
        _restoring = true;
        try {
          final owner = await _owner.read();
          if (_session.isCurrent(bootEpoch)) {
            _restoredOwner = owner;
            _restoredEpoch = bootEpoch;
            // The persisted session is trusted with the Waves of the account it
            // was confirmed for, if any.
            _signedInEpoch = bootEpoch;
            await _local.restoreWaveOwner(owner, mark: _session.fingerprint);
          }
        } catch (error, stackTrace) {
          await AppLogger.warning(
            'Could not read cloud owner during startup',
            operation: 'owlsonic.sync.start',
            error: error,
            stackTrace: stackTrace,
          );
        } finally {
          _restoring = false;
        }
      }
      if (_session.epoch == bootEpoch) {
        await _onAuth(_session.status, restoredBoot: true);
      }
    } finally {
      _local.settleDeviceWaveScope(
        fallback: _session.status == AuthStatus.signedOut
            ? WaveOwner.local
            : null,
      );
    }
  }

  Future<void> _enqueueAuth(Future<void> Function() action) {
    final next = _authSerial.then((_) => action()).catchError((_) {});
    _authSerial = next;
    return next;
  }

  Future<void> _onAuth(AuthStatus status, {bool restoredBoot = false}) async {
    switch (status) {
      case AuthStatus.unknown:
        return;
      case AuthStatus.signedOut:
        final signOutEpoch = _session.epoch;
        // Now, not after the purge: a pass that is still running can take a
        // while, and the outgoing account's Wave must not continue meanwhile.
        if (!_session.isSignedIn) {
          _signedInEpoch = null;
          _onOwnerChanged?.call(null);
          _local.switchWaveOwner(WaveOwner.local);
          _poll?.cancel();
          _poll = null;
          _cancelAutoRetry();
          _retryAttempt = 0;
          _accountId = null;
          _accountEpoch = null;
        }
        await _enqueueAuth(() async {
          // A pass already running would keep writing the old account's rows
          // and cursor after the purge; let it finish first.
          final running = _running;
          if (running != null) await running.catchError((_) {});
          // In per-account SQLite mode, AccountWorkspaceController closes this
          // database and switches to owlsonic_guest.sqlite; keep this account's
          // cached rows and sync cursor intact on disk for instant re-entry.
          if (isolatedAccountId != null) return;
          // Signed in again meanwhile (or superseded by a newer epoch):
          // _ensureOwner purges the old account if needed.
          if (_session.epoch != signOutEpoch || _session.isSignedIn) return;
          await _runPurge();
        });
      case AuthStatus.signedIn:
        // A new sign-in, also one that replaces a session without a sign-out
        // between them, is another account's context: no Wave is usable until
        // `/v1/me` says whose it is.
        final epoch = _session.epoch;
        final isRestore = restoredBoot || _restoring;
        if (!isRestore) {
          if (_signedInEpoch != epoch) {
            _onOwnerChanged?.call(null);
            _local.switchWaveOwner(null);
          }
          _signedInEpoch = epoch;
        }
        // A token rotation of the verified session: its trusted mark follows
        // (if this write is lost, the next start trusts nothing - never more).
        final accountId = _accountId;
        if (!isRestore && accountId != null && _accountEpoch == epoch) {
          unawaited(
            _local.verifyWaveOwner(accountId, mark: _session.fingerprint),
          );
        }
        _retryAttempt = 0;
        _poll ??= Timer.periodic(pollInterval, (_) => requestSync());
        unawaited(requestSync());
    }
  }

  void _cancelAutoRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  void _scheduleAutoRetry({Duration? serverHint}) {
    final base = autoRetryBaseDelay;
    if (base == null || !_inForeground || !_session.isSignedIn) return;
    _cancelAutoRetry();
    final shift = _retryAttempt.clamp(0, 4);
    _retryAttempt++;
    var delay = Duration(milliseconds: base.inMilliseconds * (1 << shift));
    if (serverHint != null && serverHint > delay) {
      delay = serverHint;
    }
    if (delay > pollInterval) {
      delay = pollInterval;
    }
    _retryTimer = Timer(delay, () {
      _retryTimer = null;
      if (_inForeground && _session.isSignedIn) {
        unawaited(requestSync());
      }
    });
  }

  /// Request a sync. Concurrent requests share the running pass, and one more
  /// pass runs afterwards if something was requested meanwhile.
  Future<void> requestSync() {
    if (!_configured || !_session.isSignedIn) return Future.value();
    _cancelAutoRetry();
    final running = _running;
    if (running != null) {
      _again = true;
      return running;
    }
    final future = _loop();
    _running = future;
    return future.whenComplete(() {
      if (identical(_running, future)) _running = null;
    });
  }

  /// App lifecycle hook: foreground → sync now and keep polling; background →
  /// stop the timer.
  void setForeground(bool foreground) {
    _inForeground = foreground;
    if (!foreground) {
      _poll?.cancel();
      _poll = null;
      _cancelAutoRetry();
      return;
    }
    if (_session.status == AuthStatus.unknown) {
      unawaited(_session.restore().catchError((_) {}));
      return;
    }
    if (_session.isSignedIn) {
      _retryAttempt = 0;
      _poll ??= Timer.periodic(pollInterval, (_) => requestSync());
      unawaited(requestSync());
    }
  }

  Future<void> _loop() async {
    do {
      _again = false;
      await _pass();
    } while (_again && _session.isSignedIn);
  }

  /// Every request of a pass is bound to the session it started in; when that
  /// session ends (sign-out, another account) the pass stops before writing
  /// anything for it.
  Future<void> _pass() {
    final epoch = _session.epoch;
    return _session.bind(epoch, () => _boundPass(epoch));
  }

  Future<void> _boundPass(int epoch) async {
    _emit(CloudSyncPhase.syncing);
    try {
      final accountId = await _ensureOwner(epoch);
      if (accountId == null || !_session.isCurrent(epoch)) {
        _emit(CloudSyncPhase.idle);
        return;
      }
      await _runEngine(accountId, epoch);
      if (!_session.isCurrent(epoch)) {
        _emit(CloudSyncPhase.idle);
        return;
      }
      for (final hook in _afterSync) {
        try {
          await hook();
        } catch (error) {
          await AppLogger.warning(
            'Post-sync step failed: $error',
            operation: 'owlsonic.sync.after',
          );
        }
      }
      _retryAttempt = 0;
      _cancelAutoRetry();
      _reportedFailureEpoch = null;
      _current = CloudSyncStatus(lastSyncedAt: DateTime.now().toUtc());
      if (!_status.isClosed) _status.add(_current);
      AppLogger.event(
        'sync.completed',
        message: 'Cloud sync pass completed',
      );
    } on SyncEventRejected catch (rejected) {
      // The page was not applied and the cursor did not move.
      _emit(CloudSyncPhase.failed, code: 'sync_event_rejected');
      _reportPersistentFailure('unsupported');
      await AppLogger.warning(
        'Sync stopped at an unsupported or malformed event',
        operation: 'owlsonic.sync.rejected',
        error:
            'type=${rejected.type} version=${rejected.version} '
            'event_id=${rejected.eventId} reason=${rejected.reason}',
      );
    } on OwlSonicApiException catch (error) {
      if (error.code == OwlSonicApiException.sessionChanged.code) {
        // The session ended mid-pass; nothing more was written for it.
        _emit(CloudSyncPhase.idle);
        return;
      }
      // Offline or server trouble: keep the local library and cursor as is.
      _emit(CloudSyncPhase.failed, code: error.code);
      if (error.isNetwork || error.retryable) {
        _scheduleAutoRetry(serverHint: error.retryAfter);
      } else if (!error.isUnauthorized) {
        _reportPersistentFailure('server');
      }
      await AppLogger.warning(
        'Sync failed: ${error.code} status=${error.statusCode} '
        'network=${error.isNetwork} (request_id=${error.requestId})',
        operation: 'owlsonic.sync',
      );
    } catch (error, stackTrace) {
      _emit(CloudSyncPhase.failed, code: 'local_apply_failed');
      _reportPersistentFailure('storage');
      await AppLogger.warning(
        'Sync apply failed',
        operation: 'owlsonic.sync.apply',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _runEngine(String accountId, int epoch) async {
    bool current() => _session.isCurrent(epoch);
    await _prepare?.call();
    if (!current()) throw OwlSonicApiException.sessionChanged;
    final cursors = _SessionGuardedCursors(_cursorsFor(accountId), current);
    final snapshotPending = _snapshotPendingStore(accountId);
    final engine = SyncEngine(
      remote: _remote,
      cursors: cursors,
      applier: _SessionGuardedApplier(_local, current),
      pageSize: pageSize,
    );
    final epochs = _epochsFor?.call(accountId);
    // The epoch says under which parser support this account consumes events.
    // No stored epoch means a build that never skipped (it failed instead), so
    // its cursor is complete; record the current epoch BEFORE pulling, so a run
    // that skips events and then fails is not mistaken for a complete one.
    // A lower stored epoch means events may have been skipped: drop the cursor
    // and record the new epoch only once the whole bootstrap finished.
    final stored = await epochs?.read();
    if (epochs != null && stored == null && current()) {
      await epochs.write(_supportEpoch);
    }
    if (stored != null && stored < _supportEpoch) await cursors.clear();
    await _reconcileView(accountId, cursors, current);
    if (await snapshotPending.read()) {
      await cursors.clear();
    }
    if (await cursors.read() == null) {
      if (current()) await snapshotPending.write(true);
      _local.beginSnapshot();
    }
    try {
      await engine.run();
    } on OwlSonicApiException catch (error) {
      if (error.code != 'INVALID_SYNC_CURSOR') rethrow;
      // Server says: restart without cursor. Re-bootstrap from scratch.
      await cursors.clear();
      if (current()) await snapshotPending.write(true);
      _local.beginSnapshot();
      await engine.run();
    }
    if (current()) {
      await snapshotPending.write(false);
    }
    if (epochs != null &&
        current() &&
        stored != null &&
        stored < _supportEpoch) {
      await epochs.write(_supportEpoch);
    }
  }

  /// A cursor is only valid for the sync view it was issued under. When the
  /// view changes (legacy to capable, capable to legacy) the account's server
  /// projection is rebuilt from a fresh bootstrap. Device-owned state - local
  /// files, local-only tracks, offline copies, Waves, queues - is not touched;
  /// going back to the legacy view also drops the external-item projection,
  /// which only the capable view can restore.
  Future<void> _reconcileView(
    String accountId,
    SyncCursorStore cursors,
    bool Function() current,
  ) async {
    final policy = _viewPolicy;
    final views = _viewsFor?.call(accountId);
    if (policy == null || views == null) return;
    final stored = await views.read();
    // No marker: a build that only knew the legacy view issued the cursor.
    policy.assume(stored ?? '');
    final view = policy.view;
    if ((stored ?? '') != view) {
      await cursors.clear();
      if (view.isEmpty) await _local.clearExternalProjection();
    }
    if (stored != view && current()) await views.write(view);
  }

  /// Resolves the signed-in account and purges cloud rows that belong to a
  /// different (previous) account before any new data is applied.
  ///
  /// A `/v1/me` answer that arrives after the session changed is discarded:
  /// it never tags the database or a cursor with the previous account.
  Future<String?> _ensureOwner(int epoch) async {
    final purging = _purging;
    if (purging != null) {
      await purging.catchError((_) {});
      if (!_session.isCurrent(epoch)) return null;
    }
    final known = _accountId;
    if (known != null && _accountEpoch == epoch) return known;
    final me = await _account.me();
    if (!_session.isCurrent(epoch)) return null;
    if (isolatedAccountId != null && me.id != isolatedAccountId) {
      // Session belongs to a different account; AccountWorkspaceController
      // is switching to that account's own SQLite file. Never touch this DB.
      return null;
    }
    final trailingPurge = _purging;
    if (trailingPurge != null) {
      await trailingPurge.catchError((_) {});
      if (!_session.isCurrent(epoch)) return null;
    }
    final stored = await _owner.read();
    if (!_session.isCurrent(epoch)) return null;
    if (stored != null && stored != me.id) {
      await _local.purgeCloudData();
      await _cursorsFor(stored).clear();
      await _snapshotPendingStore(stored).clear();
      await _runAfterPurge();
      if (!_session.isCurrent(epoch)) return null;
    } else if (stored == null) {
      await _local.clearCloudUploads();
      if (!_session.isCurrent(epoch)) return null;
    }
    await _owner.write(me.id);
    if (!_session.isCurrent(epoch)) return null;
    final mark = _session.fingerprint;
    await _local.verifyWaveOwner(me.id, mark: mark);
    if (!_session.isCurrent(epoch)) return null;
    // Tokens rotated meanwhile: record the session as it is now.
    if (_session.fingerprint != mark) {
      await _local.verifyWaveOwner(me.id, mark: _session.fingerprint);
      if (!_session.isCurrent(epoch)) return null;
    }
    _accountId = me.id;
    _accountEpoch = epoch;
    _onOwnerChanged?.call(me.id);
    return me.id;
  }

  Future<void> _runAfterPurge() async {
    for (final hook in _afterPurge) {
      try {
        await hook();
      } catch (error, stackTrace) {
        await AppLogger.warning(
          'Cleanup after cloud purge failed',
          operation: 'owlsonic.sync.purge_cleanup',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
  }

  Future<void> _runPurge() {
    final existing = _purging;
    if (existing != null) return existing;
    late final Future<void> run;
    run = _purge().whenComplete(() {
      if (identical(_purging, run)) _purging = null;
    });
    _purging = run;
    return run;
  }

  /// Each step runs even when an earlier one fails, so e.g. a database error
  /// never leaves queued plays or cached audio of the signed-out account.
  /// The owner is cleared only once the rows are gone; otherwise the next
  /// sign-in still sees the old owner and purges again.
  Future<void> _purge() async {
    String? stored;
    var purged = false;
    Future<void> step(String name, Future<void> Function() action) async {
      try {
        await action();
      } catch (error, stackTrace) {
        await AppLogger.warning(
          'Could not $name after sign-out',
          operation: 'owlsonic.sync.purge',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }

    await step(
      'read the cloud owner',
      () async => stored = await _owner.read(),
    );
    await step('purge cloud rows', () async {
      await _local.purgeCloudData();
      purged = true;
    });
    final owner = stored;
    if (owner != null) {
      await step('clear the sync cursor', () => _cursorsFor(owner).clear());
      await step(
        'clear snapshot pending flag',
        () => _snapshotPendingStore(owner).clear(),
      );
    }
    if (purged) await step('clear the cloud owner', () => _owner.write(null));
    await _runAfterPurge();
  }

  void _reportPersistentFailure(String category) {
    final epoch = _session.epoch;
    if (_reportedFailureEpoch == epoch || !_session.isSignedIn) return;
    _reportedFailureEpoch = epoch;
    unawaited(
      _analytics.logEvent(
        'sync_failed',
        properties: {'error_category': category},
      ),
    );
  }

  void _emit(CloudSyncPhase phase, {String? code}) {
    _current = CloudSyncStatus(
      phase: phase,
      lastSyncedAt: _current.lastSyncedAt,
      lastErrorCode: code,
    );
    if (!_status.isClosed) _status.add(_current);
  }

  Future<void> dispose() async {
    _poll?.cancel();
    _cancelAutoRetry();
    await _networkSubscription?.cancel();
    await _authSubscription?.cancel();
    final running = _running;
    if (running != null) {
      await running
          .catchError((Object _) {})
          .timeout(const Duration(milliseconds: 400), onTimeout: () {});
    }
    if (!_status.isClosed) await _status.close();
  }
}

/// Refuses to move the cursor once the session that pulled the page ended.
class _SessionGuardedCursors implements SyncCursorStore {
  _SessionGuardedCursors(this._inner, this._current);
  final SyncCursorStore _inner;
  final bool Function() _current;

  @override
  Future<String?> read() => _inner.read();
  @override
  Future<void> write(String cursor) {
    if (!_current()) throw OwlSonicApiException.sessionChanged;
    return _inner.write(cursor);
  }

  @override
  Future<void> clear() {
    if (!_current()) throw OwlSonicApiException.sessionChanged;
    return _inner.clear();
  }
}

/// Refuses to apply a page pulled for a session that ended meanwhile.
class _SessionGuardedApplier implements SyncEventApplier {
  _SessionGuardedApplier(this._inner, this._current);
  final SyncEventApplier _inner;
  final bool Function() _current;

  @override
  Future<void> apply(SyncPage page) {
    if (!_current()) throw OwlSonicApiException.sessionChanged;
    return _inner.apply(page);
  }
}
