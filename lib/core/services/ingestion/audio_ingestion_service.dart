import 'dart:async';

import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/ingestion/audio_ingestion_worker.dart';
import 'package:owlsonic/core/services/ingestion/contribution_eligibility.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/data/datasources/local/ingestion/audio_ingestion_job_store.dart';
import 'package:owlsonic/layers/domain/entities/ingestion/audio_ingestion_job.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';

/// Decides what gets queued for contribution and keeps the worker going.
///
/// A track is queued only when it was just fetched from a provider, is
/// eligible, the account has switched sharing on and the server has the
/// feature on. Nothing is queued for earlier downloads when the user opts in
/// later: contribution is never retroactive.
class AudioIngestionService {
  AudioIngestionService({
    required AudioIngestionJobStore store,
    required AudioIngestionWorker worker,
    required AccountScope scope,
    required bool Function() sharingOn,
    required bool Function() serverEnabled,
    Stream<void>? connectivityChanges,
  }) : _store = store,
       _worker = worker,
       _scope = scope,
       _sharingOn = sharingOn,
       _serverEnabled = serverEnabled {
    if (connectivityChanges != null) {
      _connectivitySubscription = connectivityChanges.listen((_) => kick());
    }
  }

  final AudioIngestionJobStore _store;
  final AudioIngestionWorker _worker;
  final AccountScope _scope;
  final bool Function() _sharingOn;
  final bool Function() _serverEnabled;
  StreamSubscription<void>? _connectivitySubscription;

  /// Reactive view of an account's contribution jobs for presentation cubits.
  Stream<List<AudioIngestionJob>> watchFor(String ownerKey) =>
      _store.watchFor(ownerKey);

  /// Cancels a contribution job, aborting any in-flight upload and notifying
  /// the backend session when present.
  Future<void> cancel(String jobId) => _worker.cancel(jobId);

  /// A file download finished. Returns the queued job, or null when the track
  /// is not (or may not yet be) contributed.
  Future<AudioIngestionJob?> onTrackReady(Track track) async {
    final owner = _scope.ownerKey;
    if (owner == null || !_serverEnabled() || !_sharingOn()) return null;
    final check = checkContribution(track);
    if (!check.isEligible) return null;
    final claim = check.claim!;
    final job = await _store.enqueue(
      ownerKey: owner,
      trackId: track.id,
      filePath: track.filePath!,
      consentGiven: true,
      claimProvider: claim.provider,
      claimProviderTrackId: claim.providerTrackId,
    );
    kick();
    return job;
  }

  /// Failures that a second attempt cannot fix (too large, empty, no provider
  /// identity, refused by review, bad request): no retry is offered for them.
  static const permanentFailures = {
    'AUDIO_TOO_LARGE',
    'empty_file',
    'no_provider_identity',
    'rejected',
    'INVALID_REQUEST',
    'validation_error',
  };

  /// A failed upload may be tried again from the status screen. Only whole
  /// files are re-sent (the backend has no resumable upload) and only while
  /// sharing is on and the server accepts contributions.
  bool canRetry(AudioIngestionJob job) =>
      job.state == AudioIngestionState.failed &&
      !permanentFailures.contains(job.lastErrorCode) &&
      job.ownerKey == _scope.ownerKey &&
      _serverEnabled() &&
      _sharingOn();

  /// Queues the same file again as a NEW job (the failed one stays as the
  /// record). Null when a retry is not possible (see [canRetry]).
  Future<AudioIngestionJob?> retry(String jobId) async {
    final job = await _store.get(jobId);
    if (job == null || !canRetry(job)) return null;
    final again = await _store.enqueue(
      ownerKey: job.ownerKey,
      trackId: job.trackId,
      filePath: job.filePath,
      consentGiven: true,
      claimProvider: job.claimProvider,
      claimProviderTrackId: job.claimProviderTrackId,
    );
    kick();
    return again;
  }

  /// Sharing was switched on: jobs parked waiting for consent become runnable.
  Future<void> onSharingOptedIn() async {
    final owner = _scope.ownerKey;
    if (owner == null) return;
    await _store.releaseConsentWaiters(owner);
    kick();
  }

  /// Sharing was switched off: stop everything pending, locally and on the
  /// server. Audio that was already shared is not removed.
  Future<void> onSharingWithdrawn() async {
    final owner = _scope.ownerKey;
    if (owner == null) return;
    for (final job in await _store.listFor(owner)) {
      if (!job.state.isTerminal) await _worker.cancel(job.id);
    }
  }

  /// Runs a worker pass in the background; errors never reach the caller and
  /// playback is never awaited on.
  void kick() {
    unawaited(
      _worker.runOnce().catchError((Object error, StackTrace stack) {
        unawaited(
          AppLogger.warning(
            'Ingestion pass failed',
            operation: 'ingestion.pass',
            error: error.runtimeType.toString(),
          ),
        );
        return 0;
      }),
    );
  }

  Future<void> dispose() async {
    final sub = _connectivitySubscription;
    _connectivitySubscription = null;
    await sub?.cancel();
  }
}
