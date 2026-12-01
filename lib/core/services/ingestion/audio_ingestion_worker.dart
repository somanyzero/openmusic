import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/ingestion/file_digest_service.dart';
import 'package:owlsonic/core/services/ingestion/ingestion_policy.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/data/datasources/local/ingestion/audio_ingestion_job_store.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/ingestion/audio_ingestion_job.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';

class IngestionProgress {
  const IngestionProgress(this.jobId, this.sentBytes, this.totalBytes);
  final String jobId;
  final int sentBytes;
  final int totalBytes;
}

/// Drives contribution jobs through the backend's ingestion API.
///
/// The server session is the source of truth: every pass first reads it and
/// acts on ITS state, so a crash, a timeout whose outcome is unknown, or a
/// repeated start all converge. The first backend implementation uploads the
/// whole file again after a failure (there is no byte-offset resume), and a
/// finalized contribution is only a candidate - nothing is claimed available.
///
/// Playback never waits for this worker: it hashes in an isolate, sends the
/// file as a stream, and defers (not fails) on mobile data, low power or an
/// active player when the policy says so.
class AudioIngestionWorker {
  AudioIngestionWorker({
    required AudioIngestionJobStore store,
    required OwlSonic2Api api,
    required FileDigestService digests,
    required AccountScope scope,
    required IngestionPolicySettings Function() settings,
    required Future<DeviceConditions> Function() conditions,
    required CellularUsageLedger cellular,
    required bool Function() ingestionEnabled,
    int? Function()? maxUploadBytes,
    String? leaseOwner,
    math.Random? random,
    DateTime Function()? now,
    this.leaseTtl = const Duration(minutes: 2),
    this.maxBackoff = const Duration(minutes: 15),
    this.pollDelay = const Duration(seconds: 5),
  }) : _store = store,
       _api = api,
       _digests = digests,
       _scope = scope,
       _settings = settings,
       _conditions = conditions,
       _cellular = cellular,
       _enabled = ingestionEnabled,
       _maxUploadBytes = maxUploadBytes,
       _leaseOwner = leaseOwner ?? 'worker-${identityHashCode(Object())}',
       _random = random ?? math.Random(),
       _now = now {
    _scope.addListener(_onScopeChanged);
  }

  final AudioIngestionJobStore _store;
  final OwlSonic2Api _api;
  final FileDigestService _digests;
  final AccountScope _scope;
  final IngestionPolicySettings Function() _settings;
  final Future<DeviceConditions> Function() _conditions;
  final CellularUsageLedger _cellular;
  final bool Function() _enabled;
  final int? Function()? _maxUploadBytes;
  final String _leaseOwner;
  final math.Random _random;
  final DateTime Function()? _now;
  final Duration leaseTtl;
  final Duration maxBackoff;
  final Duration pollDelay;

  final _progress = StreamController<IngestionProgress>.broadcast();
  Stream<IngestionProgress> get progress => _progress.stream;

  final _cancelTokens = <String, CancelToken>{};
  Future<int>? _running;
  bool _again = false;
  bool _disposed = false;
  Timer? _wakeTimer;
  DateTime? _lastTimerTarget;

  void _onScopeChanged(String? _, String? _) {
    _wakeTimer?.cancel();
    _wakeTimer = null;
    _lastTimerTarget = null;
  }

  /// Stops scheduled background wakeups without closing streams.
  void stop() {
    _again = false;
    _wakeTimer?.cancel();
    _wakeTimer = null;
    for (final token in List<CancelToken>.of(_cancelTokens.values)) {
      if (!token.isCancelled) token.cancel('worker_stopped');
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    stop();
    _scope.removeListener(_onScopeChanged);
    final running = _running;
    if (running != null) {
      await running
          .then<void>((_) {}, onError: (Object _) {})
          .timeout(const Duration(milliseconds: 500), onTimeout: () {});
    }
    if (!_progress.isClosed) await _progress.close();
  }

  /// Processes every runnable job of the signed-in account once. Concurrent
  /// calls share one pass and schedule one follow-up pass. Returns how many
  /// jobs were worked on.
  Future<int> runOnce() {
    _lastTimerTarget = null;
    return _startPass();
  }

  Future<int> _startPass() {
    _wakeTimer?.cancel();
    _wakeTimer = null;
    final running = _running;
    if (running != null) {
      _again = true;
      return running;
    }
    late final Future<int> pass;
    pass = _runLoop().whenComplete(() {
      if (identical(_running, pass)) _running = null;
    });
    _running = pass;
    return pass;
  }

  Future<int> _runLoop() async {
    var total = 0;
    do {
      _again = false;
      total += await _runAll();
    } while (_again && !_disposed && _scope.ownerKey != null);
    if (total > 0) _lastTimerTarget = null;
    if (!_disposed) {
      await _scheduleNextWake();
    }
    return total;
  }

  Future<void> _scheduleNextWake() async {
    final work = _scope.begin();
    if (work == null || _disposed || _running != null) return;
    List<AudioIngestionJob> jobs;
    try {
      jobs = await _store.listFor(work.ownerKey);
    } catch (_) {
      return;
    }
    if (!work.isCurrent || _disposed || _running != null) return;
    DateTime? earliest;
    DateTime? latestUpdated;
    for (final job in jobs) {
      if (latestUpdated == null || job.updatedAt.isAfter(latestUpdated)) {
        latestUpdated = job.updatedAt;
      }
      if (job.state != AudioIngestionState.queued || job.leaseOwner != null) {
        continue;
      }
      final nextAt = job.nextAttemptAt;
      if (nextAt == null) {
        earliest = latestUpdated;
        break;
      }
      if (earliest == null || nextAt.isBefore(earliest)) {
        earliest = nextAt;
      }
    }
    if (earliest == null) return;
    if (_lastTimerTarget != null && earliest == _lastTimerTarget) return;

    final DateTime referenceNow;
    final customNow = _now;
    if (customNow != null) {
      referenceNow = customNow();
    } else {
      final wallNow = DateTime.now();
      if (latestUpdated != null &&
          wallNow.difference(latestUpdated).abs() >
              const Duration(minutes: 30)) {
        referenceNow = latestUpdated;
      } else {
        referenceNow = wallNow;
      }
    }
    final rawDelay = earliest.difference(referenceNow);
    final delay = rawDelay.isNegative ? Duration.zero : rawDelay;
    final target = earliest;
    _wakeTimer?.cancel();
    _wakeTimer = Timer(delay, () {
      _wakeTimer = null;
      if (_disposed || !work.isCurrent) return;
      _lastTimerTarget = target;
      unawaited(_startPass().catchError((_) => 0));
    });
  }

  Future<int> _runAll() async {
    await _store.recoverStaleLeases();
    var worked = 0;
    while (true) {
      final work = _scope.begin();
      if (work == null) return worked;
      final job = await _store.claimNext(
        ownerKey: work.ownerKey,
        leaseOwner: _leaseOwner,
        lease: leaseTtl,
      );
      if (job == null || !work.isCurrent) return worked;
      worked++;
      await _processJob(job, work);
    }
  }

  /// Cancels a job: the server session is cancelled when there is one and the
  /// job is stopped locally even if the server cannot be reached.
  Future<void> cancel(String jobId) async {
    _cancelTokens[jobId]?.cancel('job cancelled');
    final job = await _store.get(jobId);
    if (job == null || job.state.isTerminal) return;
    final work = _scope.begin();
    final sessionId = job.serverSessionId;
    if (sessionId != null && work != null && work.ownerKey == job.ownerKey) {
      try {
        await _api.cancelIngestion(sessionId);
      } on OwlSonicApiException catch (error) {
        // 404/409: already gone or already final; anything else: the session
        // expires on the server by itself.
        await AppLogger.info(
          'Ingestion cancel not confirmed: ${error.code}',
          operation: 'ingestion.cancel',
        );
      }
    }
    await _store.cancelJob(jobId);
  }

  Future<void> _processJob(AudioIngestionJob job, AccountWork work) async {
    final token = CancelToken();
    _cancelTokens[job.id] = token;
    final heartbeat = Timer.periodic(leaseTtl ~/ 3, (_) {
      unawaited(
        _store
            .renewLease(job.id, leaseOwner: _leaseOwner, lease: leaseTtl)
            .catchError((_) => false),
      );
    });
    _Outcome outcome;
    try {
      outcome = await _drive(job, work, token);
    } on OwlSonicApiException catch (error) {
      outcome = _fromApiError(job, error);
    } on _NoClaim {
      outcome = const _Fail('no_provider_identity');
    } on _FileChanged {
      outcome = const _Restart('file_changed');
    } on FileDigestException catch (error) {
      outcome = error.code == 'file_changed'
          ? const _Requeue(Duration(seconds: 2), 'file_changed')
          : _Fail(error.code);
    } on DioException catch (error) {
      outcome = error.type == DioExceptionType.cancel
          ? const _Requeue(Duration.zero, 'cancelled')
          : _Requeue(_backoff(job.attempts), 'network');
    } catch (error, stack) {
      await AppLogger.warning(
        'Ingestion step failed unexpectedly',
        operation: 'ingestion.step',
        error: error.runtimeType.toString(),
        stackTrace: stack,
      );
      outcome = _Requeue(_backoff(job.attempts), 'unexpected');
    } finally {
      heartbeat.cancel();
      _cancelTokens.remove(job.id);
    }
    if (!work.isCurrent) {
      // The account changed: the lease is released by the scope listener, the
      // job stays queued for its owner.
      await _store.advance(
        job.id,
        leaseOwner: _leaseOwner,
        state: AudioIngestionState.queued,
      );
      return;
    }
    await _apply(job, outcome);
  }

  Future<void> _apply(AudioIngestionJob job, _Outcome outcome) async {
    switch (outcome) {
      case _Done():
        await _store.advance(
          job.id,
          leaseOwner: _leaseOwner,
          state: AudioIngestionState.done,
          resetAttempts: true,
        );
      case _Fail(:final code):
        await _store.advance(
          job.id,
          leaseOwner: _leaseOwner,
          state: AudioIngestionState.failed,
          errorCode: code,
        );
      case _Consent():
        await _store.advance(
          job.id,
          leaseOwner: _leaseOwner,
          state: AudioIngestionState.waitingForConsent,
        );
      case _Restart(:final code):
        await _store.restartSession(
          job.id,
          leaseOwner: _leaseOwner,
          errorCode: code,
        );
      case _Requeue(:final after, :final code, :final progressed):
        await _store.advance(
          job.id,
          leaseOwner: _leaseOwner,
          state: AudioIngestionState.queued,
          errorCode: code,
          retryAfter: after == Duration.zero ? null : after,
          resetAttempts: progressed,
        );
    }
  }

  Duration _backoff(int attempts) {
    final base = Duration(seconds: 5 * (1 << math.min(attempts, 8)));
    final capped = base > maxBackoff ? maxBackoff : base;
    return capped + Duration(milliseconds: _random.nextInt(1000));
  }

  _Outcome _fromApiError(AudioIngestionJob job, OwlSonicApiException error) {
    if (error.code == OwlSonicApiException.sessionChanged.code) {
      return const _Requeue(Duration.zero, 'session_changed');
    }
    if (error.isCancelled) {
      return const _Requeue(Duration.zero, 'cancelled');
    }
    if (error.isUnauthorized) {
      return const _Requeue(Duration(minutes: 1), 'unauthorized');
    }
    switch (error.code) {
      case 'SHARING_CONSENT_REQUIRED':
        return const _Consent();
      case 'AUDIO_TOO_LARGE':
      case 'INVALID_REQUEST':
      case 'validation_error':
        return _Fail(error.code);
      case 'AUDIO_INGESTION_EXPIRED' ||
          'AUDIO_INGESTION_NOT_FOUND' ||
          'IDEMPOTENCY_KEY_REUSED':
        return _Restart(error.code);
      case 'INGESTION_LIMIT_EXCEEDED':
        // A sharing cap: try again much later, never fail the file for it.
        return _Requeue(
          error.retryAfter ?? const Duration(hours: 6),
          error.code,
        );
      case 'UPLOAD_SIZE_MISMATCH' || 'UPLOAD_INTEGRITY_FAILED':
        // The bytes sent were not the bytes declared: declare them again.
        return _Restart(error.code);
      case 'INGESTION_STATE_CONFLICT' || 'INGESTION_NOT_READY':
        return _Requeue(error.retryAfter ?? pollDelay, error.code);
    }
    if (error.isNetwork || error.retryable || error.statusCode == 429) {
      return _Requeue(error.retryAfter ?? _backoff(job.attempts), error.code);
    }
    return _Fail(error.code);
  }

  Future<_Outcome> _drive(
    AudioIngestionJob job,
    AccountWork work,
    CancelToken token,
  ) async {
    if (!_enabled())
      return const _Requeue(Duration(minutes: 15), 'feature_off');

    final sharing = await work.guard(_api.sharing);
    if (sharing == null)
      return const _Requeue(Duration.zero, 'session_changed');
    if (!sharing.contributeSharedAudio) return const _Consent();

    // Policy first: nothing is hashed or sent while the device says no.
    final size = await _fileSize(job);
    final decision = IngestionPolicy(_settings()).decide(
      conditions: await _conditions(),
      jobBytes: size,
      cellularBytesUsedToday: await _cellular.usedToday(),
    );
    if (decision is Defer) {
      return _Requeue(decision.recheckAfter, 'policy_${decision.reason.name}');
    }
    final limit = _maxUploadBytes?.call();
    if (limit != null && size > limit) return const _Fail('AUDIO_TOO_LARGE');
    if (size <= 0) return const _Fail('empty_file');

    var view = await _currentView(job);
    // Every transition is bounded; the loop only follows server states.
    for (var step = 0; step < 6; step++) {
      switch (view?.state) {
        case null:
          view = await _createSession(job, work);
        case IngestionServerState.created || IngestionServerState.uploading:
          view = await _upload(job, view!, work, token);
          if (view.state == IngestionServerState.created ||
              view.state == IngestionServerState.uploading) {
            return _Requeue(_backoff(job.attempts), 'upload_incomplete');
          }
        case IngestionServerState.uploaded || IngestionServerState.processing:
          return _Requeue(
            Duration(seconds: view!.retryAfterSeconds ?? pollDelay.inSeconds),
            null,
            progressed: true,
          );
        case IngestionServerState.processed:
          view = await _api.finalizeIngestion(view!.id);
        case IngestionServerState.finalized:
          return const _Done();
        case IngestionServerState.rejected:
          return _Fail(view!.rejectCode ?? 'rejected');
        case IngestionServerState.expired || IngestionServerState.cancelled:
          return _Restart('session_${view!.state.name}');
        case IngestionServerState.unknown:
          return const _Requeue(Duration(minutes: 1), 'unknown_state');
      }
    }
    return const _Requeue(Duration(seconds: 5), 'too_many_transitions');
  }

  Future<int> _fileSize(AudioIngestionJob job) async {
    final path = _digests.resolve(job.filePath);
    try {
      return await File(path).length();
    } on FileSystemException {
      throw const FileDigestException('file_missing');
    }
  }

  Future<IngestionView?> _currentView(AudioIngestionJob job) async {
    final id = job.serverSessionId;
    if (id == null) return null;
    try {
      return await _api.ingestion(id);
    } on OwlSonicApiException catch (error) {
      // Unknown to the server: begin again with a new declaration.
      if (error.code == 'AUDIO_INGESTION_NOT_FOUND') return null;
      rethrow;
    }
  }

  Future<IngestionView> _createSession(
    AudioIngestionJob job,
    AccountWork work,
  ) async {
    final provider = job.claimProvider;
    final providerId = job.claimProviderTrackId;
    if (provider == null || providerId == null) {
      throw const _NoClaim();
    }
    final digest = await _digests.digest(job.filePath);
    await _store.advance(
      job.id,
      leaseOwner: _leaseOwner,
      state: AudioIngestionState.hashing,
      sourceSha256: digest.sha256Hex,
      sourceSizeBytes: digest.sizeBytes,
    );
    IngestionView view;
    try {
      view = await _api.createIngestion(
        idempotencyKey: job.idempotencyKey,
        sourceSha256: digest.sha256Hex,
        sizeBytes: digest.sizeBytes,
        claim: IngestionClaim(provider: provider, providerTrackId: providerId),
      );
    } on OwlSonicApiException catch (error) {
      if (error.code != 'INGESTION_ALREADY_ACTIVE') rethrow;
      // This very file already has a session (an earlier run of this app):
      // adopt it instead of creating a second one. The backend names it in
      // `error.details[0].ingestion_id`; an answer without it is matched by
      // listing the account's sessions.
      final named = _ingestionIdOf(error);
      final adopted = named != null
          ? await _api.ingestion(named)
          : await _findActive(digest.sha256Hex, provider, providerId);
      if (adopted == null ||
          adopted.sourceSha256 != digest.sha256Hex ||
          adopted.state.isTerminal) {
        rethrow;
      }
      view = adopted;
    }
    if (!work.isCurrent) throw OwlSonicApiException.sessionChanged;
    await _store.advance(
      job.id,
      leaseOwner: _leaseOwner,
      state: AudioIngestionState.uploading,
      serverSessionId: view.id,
      resetAttempts: true,
    );
    return view;
  }

  static String? _ingestionIdOf(OwlSonicApiException error) {
    if (error.details.isEmpty) return null;
    final first = error.details.first;
    final id = first is Map ? first['ingestion_id'] : null;
    return id is String && id.isNotEmpty ? id : null;
  }

  Future<IngestionView?> _findActive(
    String sha,
    String provider,
    String providerId,
  ) async {
    String? cursor;
    for (var page = 0; page < 5; page++) {
      final result = await _api.ingestions(limit: 100, cursor: cursor);
      for (final view in result.items) {
        if (!view.state.isTerminal &&
            view.sourceSha256 == sha &&
            view.claim.provider == provider &&
            view.claim.providerTrackId == providerId) {
          return view;
        }
      }
      cursor = result.nextCursor;
      if (cursor == null) return null;
    }
    return null;
  }

  Future<IngestionView> _upload(
    AudioIngestionJob job,
    IngestionView view,
    AccountWork work,
    CancelToken token,
  ) async {
    // The file is read again before sending: it must still be exactly what
    // the session declared.
    final digest = await _digests.digest(job.filePath);
    if (digest.sha256Hex != view.sourceSha256 ||
        digest.sizeBytes != view.sizeBytes) {
      try {
        await _api.cancelIngestion(view.id);
      } on OwlSonicApiException {
        // best effort; the old session expires on its own
      }
      throw const _FileChanged();
    }
    await _store.advance(
      job.id,
      leaseOwner: _leaseOwner,
      state: AudioIngestionState.uploading,
    );
    final path = _digests.resolve(job.filePath);
    final result = await _api.uploadIngestionContent(
      view.id,
      length: digest.sizeBytes,
      openStream: () => File(path).openRead(),
      cancelToken: token,
      onProgress: (sent, total) {
        if (!_progress.isClosed) {
          _progress.add(IngestionProgress(job.id, sent, total));
        }
      },
    );
    // Counted once the server has the bytes, whatever it says next.
    final network = (await _conditions()).network;
    if (network != NetworkKind.unmetered) {
      await _cellular.add(digest.sizeBytes);
    }
    return result;
  }
}

sealed class _Outcome {
  const _Outcome();
}

final class _Done extends _Outcome {
  const _Done();
}

final class _Fail extends _Outcome {
  const _Fail(this.code);
  final String code;
}

final class _Consent extends _Outcome {
  const _Consent();
}

final class _Restart extends _Outcome {
  const _Restart(this.code);
  final String code;
}

final class _Requeue extends _Outcome {
  const _Requeue(this.after, this.code, {this.progressed = false});
  final Duration after;
  final String? code;
  final bool progressed;
}

/// The job has no provider identity to claim; it can never be contributed.
class _NoClaim implements Exception {
  const _NoClaim();
}

/// The file changed after the session was declared.
class _FileChanged implements Exception {
  const _FileChanged();
}
