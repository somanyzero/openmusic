import 'package:owlsonic/layers/domain/entities/cloud/auth_challenge.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_models.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_upload.dart';

abstract interface class CloudAuthRepository {
  /// Starts a registration. No tokens are issued: the account stays signed
  /// out until [verifyEmail] succeeds. The pending registration is persisted.
  Future<CodeChallenge> register({
    required String email,
    required String password,
  });
  Future<void> login({required String email, required String password});

  Future<PendingVerification?> pendingVerification();
  Future<void> clearPendingVerification();

  /// Completes registration with the e-mailed code and signs in.
  Future<void> verifyEmail({required String email, required String code});
  Future<CodeChallenge> resendVerification({required String email});

  Future<CodeChallenge> forgotPassword({required String email});

  /// On success every stored session is dropped; the user must log in again.
  Future<void> resetPassword({
    required String email,
    required String code,
    required String newPassword,
  });

  /// Revokes the server session (best effort) and always clears local tokens.
  Future<void> logout();
}

abstract interface class CloudAccountRepository {
  Future<CloudUser> me();
  Future<StorageUsage> usage();
  Future<List<CloudDevice>> devices();
  Future<void> revokeDevice(String deviceId);

  /// Server-side deletion request. Returns the backend status, e.g.
  /// `deletion_pending`. Local tokens are cleared on success.
  Future<String> deleteAccount({required String password});
}

abstract interface class CloudLibraryRepository {
  Future<CloudPage<CloudLibraryItem>> list({String? cursor, int? limit});
  Future<CloudLibraryItem> get(String trackId);
  Future<CloudLibraryItem> patch(String trackId, LibraryItemPatch patch);
  Future<void> delete(String trackId);
  Future<SignedUrl> playbackUrl(String trackId);
  Future<SignedUrl> artworkUrl(String trackId);
}

class ProviderBatchClaimCandidate {
  const ProviderBatchClaimCandidate({
    required this.clientRef,
    required this.trackId,
    required this.provider,
    required this.providerTrackId,
    required this.title,
    this.artistName,
    this.albumTitle,
    this.durationMs,
    this.year,
    this.favorite = false,
  });

  final String clientRef;
  final String trackId;
  final String provider;
  final String providerTrackId;
  final String title;
  final String? artistName;
  final String? albumTitle;
  final int? durationMs;
  final int? year;
  final bool favorite;
}

abstract interface class CloudProviderClaimRepository {
  /// Attaches already-verified shared pool audio for `(provider, providerTrackId)`
  /// directly to the caller's library (`0` bytes uploaded). Returns `null` when
  /// the server does not hold verified audio yet (`upload_required`) or when an
  /// older backend does not expose `/v1/library/claim-provider` (`404`).
  Future<CloudLibraryItem?> claimProviderTrack({
    required String trackId,
    required String provider,
    required String providerTrackId,
    required String title,
    String? artistName,
    String? albumTitle,
    int? year,
  });

  /// Batch-claims up to hundreds of tracks against `/v1/library/claim-batch`,
  /// returning a map from `clientRef` to claimed [CloudLibraryItem]. Gracefully
  /// returns an empty map when the server returns `404` or has no matches.
  Future<Map<String, CloudLibraryItem>> claimBatch(
    List<ProviderBatchClaimCandidate> items,
  ) async => const {};
}

abstract interface class CloudPlaylistRepository {
  Future<CloudPage<CloudPlaylistSummary>> list({String? cursor, int? limit});
  Future<CloudPlaylist> create({required String id, required String name});
  Future<CloudPlaylist> get(String playlistId);
  Future<CloudPlaylist> rename(String playlistId, String name);
  Future<void> delete(String playlistId);
  Future<CloudPlaylistItem> addItem(
    String playlistId, {
    required String itemId,
    required String trackId,
    int? index,
  });
  Future<CloudPlaylist> reorder(String playlistId, List<String> itemIds);
  Future<void> removeItem(String playlistId, String itemId);
}

abstract interface class CloudHistoryRepository {
  Future<CloudPage<CloudHistoryItem>> list({String? cursor, int? limit});
  Future<PlayEventsResult> submit(List<PlayEvent> events);
}

abstract interface class CloudDiscoverRepository {
  Future<CloudPage<DiscoverCandidate>> candidates({String? cursor, int? limit});
  Future<CloudLibraryItem> addToLibrary(String trackId);
  Future<SignedUrl> artworkUrl(String trackId);
}

abstract interface class CloudSyncRepository {
  Future<SyncPage> pull({String? cursor, int? limit});
}

abstract interface class CloudTrackUploadRepository {
  Future<CloudTrack> upload(
    CloudUploadRequest request, {
    void Function(int sent, int total)? onProgress,
    Future<void>? cancelled,
  });
}
