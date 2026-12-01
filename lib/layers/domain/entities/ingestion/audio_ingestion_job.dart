import 'package:equatable/equatable.dart';

/// Client-side life of a contribution job. These are the app's own states; the
/// backend's session states are tracked separately through the server session
/// id and are never copied here.
enum AudioIngestionState {
  /// Waiting for the worker (new, or a retry after a delay).
  queued,

  /// Computing the SHA-256 of the file.
  hashing,

  /// Sending the bytes.
  uploading,

  /// Upload accepted; committing the contribution.
  finalizing,

  /// Terminal: the contribution was committed.
  done,

  /// Terminal: retrying cannot help (invalid audio, file gone, rejected).
  failed,

  /// Terminal: the user or an account change cancelled it.
  cancelled,

  /// Not running until the user makes the account-wide sharing choice.
  waitingForConsent;

  bool get isTerminal => switch (this) {
    done || failed || cancelled => true,
    _ => false,
  };

  static AudioIngestionState fromName(String name) =>
      values.firstWhere((s) => s.name == name, orElse: () => failed);
}

class AudioIngestionJob extends Equatable {
  const AudioIngestionJob({
    required this.id,
    required this.ownerKey,
    required this.trackId,
    required this.filePath,
    required this.state,
    required this.idempotencyKey,
    required this.attempts,
    required this.createdAt,
    required this.updatedAt,
    this.sourceSha256,
    this.sourceSizeBytes,
    this.serverSessionId,
    this.claimProvider,
    this.claimProviderTrackId,
    this.nextAttemptAt,
    this.lastErrorCode,
    this.leaseOwner,
    this.leaseUntil,
  });

  final String id;
  final String ownerKey;
  final String trackId;
  final String filePath;
  final AudioIngestionState state;
  final String idempotencyKey;
  final int attempts;
  final DateTime createdAt;
  final DateTime updatedAt;
  final String? sourceSha256;
  final int? sourceSizeBytes;
  final String? serverSessionId;
  final String? claimProvider;
  final String? claimProviderTrackId;
  final DateTime? nextAttemptAt;
  final String? lastErrorCode;
  final String? leaseOwner;
  final DateTime? leaseUntil;

  @override
  List<Object?> get props => [
    id,
    ownerKey,
    trackId,
    filePath,
    state,
    idempotencyKey,
    attempts,
    createdAt,
    updatedAt,
    sourceSha256,
    sourceSizeBytes,
    serverSessionId,
    claimProvider,
    claimProviderTrackId,
    nextAttemptAt,
    lastErrorCode,
    leaseOwner,
    leaseUntil,
  ];
}
