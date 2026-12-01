import 'package:drift/drift.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/domain/entities/ingestion/audio_ingestion_job.dart';
import 'package:uuid/uuid.dart';

/// Persistent queue of contribution jobs. Every read and claim is scoped to an
/// owner (account), so one account's jobs are invisible to another's worker.
class AudioIngestionJobStore {
  AudioIngestionJobStore(
    this._db, {
    DateTime Function()? now,
    String Function()? newId,
  }) : _now = now ?? DateTime.now,
       _newId = newId ?? (() => const Uuid().v7());

  final AppDatabase _db;
  final DateTime Function() _now;
  final String Function() _newId;

  $AudioIngestionJobTableTable get _t => _db.audioIngestionJobTable;

  /// Queues [trackId] for [ownerKey]. Returns the existing unfinished job when
  /// there is one (an idempotent enqueue), otherwise a new `queued` job - or a
  /// `waitingForConsent` one when [consentGiven] is false.
  Future<AudioIngestionJob> enqueue({
    required String ownerKey,
    required String trackId,
    required String filePath,
    required bool consentGiven,
    String? claimProvider,
    String? claimProviderTrackId,
  }) => _db.transaction(() async {
    final existing =
        await (_db.select(_t)..where(
              (r) =>
                  r.ownerKey.equals(ownerKey) &
                  r.trackId.equals(trackId) &
                  r.state.isNotIn(_terminal),
            ))
            .getSingleOrNull();
    if (existing != null) return _map(existing);
    final now = _now();
    final id = _newId();
    await _db
        .into(_t)
        .insert(
          AudioIngestionJobTableCompanion.insert(
            id: id,
            ownerKey: ownerKey,
            trackId: trackId,
            filePath: filePath,
            state:
                (consentGiven
                        ? AudioIngestionState.queued
                        : AudioIngestionState.waitingForConsent)
                    .name,
            idempotencyKey: _newId(),
            claimProvider: Value(claimProvider),
            claimProviderTrackId: Value(claimProviderTrackId),
            createdAt: now,
            updatedAt: now,
          ),
        );
    return (await get(id))!;
  });

  Future<AudioIngestionJob?> get(String id) async {
    final row = await (_db.select(
      _t,
    )..where((r) => r.id.equals(id))).getSingleOrNull();
    return row == null ? null : _map(row);
  }

  Future<List<AudioIngestionJob>> listFor(String ownerKey) async {
    final rows =
        await (_db.select(_t)
              ..where((r) => r.ownerKey.equals(ownerKey))
              ..orderBy([(r) => OrderingTerm.asc(r.createdAt)]))
            .get();
    return rows.map(_map).toList();
  }

  /// The same list, kept up to date (status screen).
  Stream<List<AudioIngestionJob>> watchFor(String ownerKey) =>
      (_db.select(_t)
            ..where((r) => r.ownerKey.equals(ownerKey))
            ..orderBy([(r) => OrderingTerm.desc(r.createdAt)]))
          .watch()
          .map((rows) => rows.map(_map).toList());

  /// Takes the oldest job of [ownerKey] that is runnable now: `queued`, past
  /// its retry time and not leased by someone else. Returns null when none.
  Future<AudioIngestionJob?> claimNext({
    required String ownerKey,
    required String leaseOwner,
    Duration lease = const Duration(minutes: 2),
  }) => _db.transaction(() async {
    final now = _now();
    final candidates =
        await (_db.select(_t)
              ..where(
                (r) =>
                    r.ownerKey.equals(ownerKey) &
                    r.state.equals(AudioIngestionState.queued.name) &
                    (r.nextAttemptAt.isNull() |
                        r.nextAttemptAt.isSmallerOrEqualValue(now)) &
                    (r.leaseUntil.isNull() |
                        r.leaseUntil.isSmallerOrEqualValue(now)),
              )
              ..orderBy([(r) => OrderingTerm.asc(r.createdAt)])
              ..limit(1))
            .get();
    if (candidates.isEmpty) return null;
    final row = candidates.single;
    await (_db.update(_t)..where((r) => r.id.equals(row.id))).write(
      AudioIngestionJobTableCompanion(
        leaseOwner: Value(leaseOwner),
        leaseUntil: Value(now.add(lease)),
        attempts: Value(row.attempts + 1),
        updatedAt: Value(now),
      ),
    );
    return get(row.id);
  });

  /// Moves a job the caller leases to [state]. A stale holder (lease lost or
  /// job already terminal/cancelled) changes nothing and gets false.
  Future<bool> advance(
    String id, {
    required String leaseOwner,
    required AudioIngestionState state,
    String? sourceSha256,
    int? sourceSizeBytes,
    String? serverSessionId,
    String? errorCode,
    Duration? retryAfter,
    bool resetAttempts = false,
  }) async {
    final now = _now();
    // A job that is finished, waiting for a retry or parked for consent is
    // not being worked on: it must not stay leased.
    final releasesLease =
        state.isTerminal ||
        state == AudioIngestionState.queued ||
        state == AudioIngestionState.waitingForConsent;
    final changed =
        await (_db.update(_t)..where(
              (r) =>
                  r.id.equals(id) &
                  r.leaseOwner.equals(leaseOwner) &
                  r.state.isNotIn(_terminal),
            ))
            .write(
              AudioIngestionJobTableCompanion(
                state: Value(state.name),
                sourceSha256: sourceSha256 == null
                    ? const Value.absent()
                    : Value(sourceSha256),
                sourceSizeBytes: sourceSizeBytes == null
                    ? const Value.absent()
                    : Value(sourceSizeBytes),
                serverSessionId: serverSessionId == null
                    ? const Value.absent()
                    : Value(serverSessionId),
                attempts: resetAttempts ? const Value(0) : const Value.absent(),
                lastErrorCode: Value(errorCode),
                nextAttemptAt: Value(
                  retryAfter == null ? null : now.add(retryAfter),
                ),
                leaseOwner: releasesLease
                    ? const Value(null)
                    : const Value.absent(),
                leaseUntil: releasesLease
                    ? const Value(null)
                    : const Value.absent(),
                updatedAt: Value(now),
              ),
            );
    return changed > 0;
  }

  /// The server session is gone or the file changed: the job starts over with
  /// a NEW idempotency key (the old key is bound to the old declaration) and
  /// no session. Only the lease holder can do it.
  Future<bool> restartSession(
    String id, {
    required String leaseOwner,
    String? errorCode,
  }) async =>
      await (_db.update(_t)..where(
            (r) =>
                r.id.equals(id) &
                r.leaseOwner.equals(leaseOwner) &
                r.state.isNotIn(_terminal),
          ))
          .write(
            AudioIngestionJobTableCompanion(
              state: Value(AudioIngestionState.queued.name),
              serverSessionId: const Value(null),
              sourceSha256: const Value(null),
              sourceSizeBytes: const Value(null),
              idempotencyKey: Value(_newId()),
              attempts: const Value(0),
              lastErrorCode: Value(errorCode),
              nextAttemptAt: const Value(null),
              leaseOwner: const Value(null),
              leaseUntil: const Value(null),
              updatedAt: Value(_now()),
            ),
          ) >
      0;

  /// Extends a lease the caller still holds.
  Future<bool> renewLease(
    String id, {
    required String leaseOwner,
    Duration lease = const Duration(minutes: 2),
  }) async =>
      await (_db.update(_t)..where(
            (r) =>
                r.id.equals(id) &
                r.leaseOwner.equals(leaseOwner) &
                r.state.isNotIn(_terminal),
          ))
          .write(
            AudioIngestionJobTableCompanion(
              leaseUntil: Value(_now().add(lease)),
            ),
          ) >
      0;

  /// After a crash: jobs whose lease expired while they were hashing,
  /// uploading or finalizing go back to `queued` (they restart from the
  /// server session state, never from partially sent bytes).
  Future<int> recoverStaleLeases() =>
      (_db.update(_t)..where(
            (r) =>
                r.state.isIn([
                  AudioIngestionState.hashing.name,
                  AudioIngestionState.uploading.name,
                  AudioIngestionState.finalizing.name,
                ]) &
                r.leaseUntil.isSmallerOrEqualValue(_now()),
          ))
          .write(
            AudioIngestionJobTableCompanion(
              state: Value(AudioIngestionState.queued.name),
              leaseOwner: const Value(null),
              leaseUntil: const Value(null),
              updatedAt: Value(_now()),
            ),
          );

  /// The account is no longer the active one (sign-out, another account):
  /// jobs it had in flight go back to `queued` at once instead of waiting for
  /// their leases to expire, so it resumes cleanly when the account returns.
  /// Nothing is cancelled and no file is touched.
  Future<int> releaseLeasesFor(String ownerKey) =>
      (_db.update(_t)..where(
            (r) =>
                r.ownerKey.equals(ownerKey) &
                r.state.isIn([
                  AudioIngestionState.hashing.name,
                  AudioIngestionState.uploading.name,
                  AudioIngestionState.finalizing.name,
                ]),
          ))
          .write(
            AudioIngestionJobTableCompanion(
              state: Value(AudioIngestionState.queued.name),
              leaseOwner: const Value(null),
              leaseUntil: const Value(null),
              updatedAt: Value(_now()),
            ),
          );

  /// Stops one job for good (the user, or a failed server cancel).
  Future<bool> cancelJob(String id) async =>
      await (_db.update(
        _t,
      )..where((r) => r.id.equals(id) & r.state.isNotIn(_terminal))).write(
        AudioIngestionJobTableCompanion(
          state: Value(AudioIngestionState.cancelled.name),
          leaseOwner: const Value(null),
          leaseUntil: const Value(null),
          updatedAt: Value(_now()),
        ),
      ) >
      0;

  /// Cancels every unfinished job of [ownerKey] (logout, account deletion,
  /// consent withdrawn). Returns how many were cancelled.
  Future<int> cancelAllFor(String ownerKey) =>
      (_db.update(_t)..where(
            (r) => r.ownerKey.equals(ownerKey) & r.state.isNotIn(_terminal),
          ))
          .write(
            AudioIngestionJobTableCompanion(
              state: Value(AudioIngestionState.cancelled.name),
              leaseOwner: const Value(null),
              leaseUntil: const Value(null),
              updatedAt: Value(_now()),
            ),
          );

  /// The account chose to share: parked jobs become runnable.
  Future<int> releaseConsentWaiters(String ownerKey) =>
      (_db.update(_t)..where(
            (r) =>
                r.ownerKey.equals(ownerKey) &
                r.state.equals(AudioIngestionState.waitingForConsent.name),
          ))
          .write(
            AudioIngestionJobTableCompanion(
              state: Value(AudioIngestionState.queued.name),
              updatedAt: Value(_now()),
            ),
          );

  static final _terminal = [
    AudioIngestionState.done.name,
    AudioIngestionState.failed.name,
    AudioIngestionState.cancelled.name,
  ];

  AudioIngestionJob _map(AudioIngestionJobTableData r) => AudioIngestionJob(
    id: r.id,
    ownerKey: r.ownerKey,
    trackId: r.trackId,
    filePath: r.filePath,
    state: AudioIngestionState.fromName(r.state),
    idempotencyKey: r.idempotencyKey,
    attempts: r.attempts,
    createdAt: r.createdAt,
    updatedAt: r.updatedAt,
    sourceSha256: r.sourceSha256,
    sourceSizeBytes: r.sourceSizeBytes,
    serverSessionId: r.serverSessionId,
    claimProvider: r.claimProvider,
    claimProviderTrackId: r.claimProviderTrackId,
    nextAttemptAt: r.nextAttemptAt,
    lastErrorCode: r.lastErrorCode,
    leaseOwner: r.leaseOwner,
    leaseUntil: r.leaseUntil,
  );
}
