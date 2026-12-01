import 'dart:async';

import 'package:owlsonic/layers/domain/entities/lyrics_resolution_state.dart';
import 'package:owlsonic/layers/domain/repositories/lyrics_resolution_task_repository.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'lyrics_backfill_service.dart';
import 'lyrics_config.dart';
import 'lyrics_resolver.dart';

class LyricsResolutionWorker {
  LyricsResolutionWorker({
    required LyricsResolutionTaskRepository tasks,
    required LyricsResolver resolver,
    required LyricsBackfill backfill,
    required LyricsConfig config,
  }) : _tasks = tasks,
       _resolver = resolver,
       _backfill = backfill,
       _config = config;

  final LyricsResolutionTaskRepository _tasks;
  final LyricsResolver _resolver;
  final LyricsBackfill _backfill;
  final LyricsConfig _config;

  bool _running = false;
  Future<void>? _loop;
  Completer<void>? _wakeSignal;
  bool _hasWakePending = false;
  DateTime? _nextScheduledRetryAt;
  StreamSubscription<int>? _pendingSubscription;
  StreamSubscription<void>? _librarySubscription;

  Future<void> start() async {
    if (_loop != null) return;
    await _tasks.resetRunning();
    _running = true;
    _hasWakePending = false;
    _subscribeSignals();
    final loop = _run();
    _loop = loop;
    unawaited(
      loop.whenComplete(() {
        if (identical(_loop, loop)) _loop = null;
      }),
    );
  }

  /// Wakes the worker immediately when new work or library changes arrive.
  void notifyWorkAvailable() {
    if (!_running) return;
    final signal = _wakeSignal;
    if (signal != null && !signal.isCompleted) {
      signal.complete();
    } else {
      _hasWakePending = true;
    }
  }

  void _subscribeSignals() {
    _pendingSubscription ??= _tasks.watchPendingCount().listen((count) {
      if (count > 0) notifyWorkAvailable();
    }, onError: (Object _) {});
    final backfill = _backfill;
    if (backfill is LyricsBackfillService) {
      _librarySubscription ??= backfill.changes.listen(
        (_) => notifyWorkAvailable(),
        onError: (Object _) {},
      );
    }
  }

  Future<void> _cancelSignals() async {
    final pendingSub = _pendingSubscription;
    _pendingSubscription = null;
    final librarySub = _librarySubscription;
    _librarySubscription = null;
    await pendingSub?.cancel();
    await librarySub?.cancel();
  }

  Future<void> _waitForWork() async {
    if (!_running) return;
    if (_hasWakePending) {
      _hasWakePending = false;
      return;
    }
    final signal = Completer<void>();
    _wakeSignal = signal;
    try {
      final retryAt = _nextScheduledRetryAt;
      if (retryAt != null) {
        final now = DateTime.now();
        final delay = retryAt.difference(now);
        if (delay <= Duration.zero) {
          _nextScheduledRetryAt = null;
          return;
        }
        await Future.any<void>([
          signal.future,
          Future<void>.delayed(delay).then((_) {
            if (_nextScheduledRetryAt == retryAt) {
              _nextScheduledRetryAt = null;
            }
          }),
        ]);
      } else {
        await signal.future;
      }
    } finally {
      if (identical(_wakeSignal, signal)) {
        _wakeSignal = null;
      }
    }
  }

  void _recordRetryAt(DateTime retryAt) {
    final existing = _nextScheduledRetryAt;
    if (existing == null || retryAt.isBefore(existing)) {
      _nextScheduledRetryAt = retryAt;
    }
  }

  Future<void> _run() async {
    var consecutiveErrors = 0;
    while (_running) {
      try {
        if (await processNext()) {
          consecutiveErrors = 0;
          continue;
        }
        consecutiveErrors = 0;
      } catch (error, stackTrace) {
        consecutiveErrors++;
        await AppLogger.captureException(
          error,
          stackTrace,
          operation: 'lyrics_resolution_worker.queue_loop',
          message: 'Lyrics resolution queue loop failed',
        );
        if (_running) {
          final backoffSeconds = 1 << consecutiveErrors.clamp(1, 6);
          _recordRetryAt(DateTime.now().add(Duration(seconds: backoffSeconds)));
        }
      }
      if (_running) {
        await _waitForWork();
      }
    }
  }

  Future<bool> processNext() async {
    final task = await _tasks.claimNext();
    if (task == null) return await _backfill.enqueueNextBatch() > 0;
    try {
      final state = await _resolver.resolve(task.trackId);
      if (state.status == LyricsResolutionStatus.failed) {
        final retryable =
            state.retryAt != null && task.attemptCount < _config.maxAttempts;
        if (retryable && state.retryAt != null) {
          _recordRetryAt(state.retryAt!);
        }
        await _tasks.fail(
          task.id,
          errorCode: state.failureCode ?? 'resolution_failed',
          errorMessage: null,
          requeue: retryable,
          retryAt: retryable ? state.retryAt : null,
        );
      } else {
        await _tasks.complete(task.id);
      }
    } catch (error, stackTrace) {
      await AppLogger.captureException(
        error,
        stackTrace,
        operation: 'lyrics_resolution_worker.resolve',
        message: 'Lyrics resolution failed unexpectedly',
      );
      await _tasks.fail(
        task.id,
        errorCode: 'unexpected',
        errorMessage: null,
        requeue: false,
      );
    }
    return true;
  }

  Future<void> stop() async {
    _running = false;
    _hasWakePending = false;
    final signal = _wakeSignal;
    if (signal != null && !signal.isCompleted) {
      signal.complete();
    }
    await _cancelSignals();
    await _loop;
  }
}
