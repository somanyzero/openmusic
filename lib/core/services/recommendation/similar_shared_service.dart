import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/layers/data/datasources/local/shared_playable/shared_playable_snapshot_store.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_artwork.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';

class SimilarSong {
  const SimilarSong(this.playable, this.similarity);
  final SharedPlayable playable;

  /// Cosine similarity to the seed as the SERVER computed it (both sides come
  /// from the same analysis); the client never compares embeddings of
  /// different analyses.
  final double? similarity;
}

sealed class SimilarOutcome {
  const SimilarOutcome();
}

final class SimilarFound extends SimilarOutcome {
  const SimilarFound(this.songs);
  final List<SimilarSong> songs;
}

/// 200 with `seed.status = seed_not_analyzed`: not an error, nothing invented.
final class SimilarSeedNotAnalyzed extends SimilarOutcome {
  const SimilarSeedNotAnalyzed();
}

/// 200, analyzed seed, no eligible candidate.
final class SimilarNone extends SimilarOutcome {
  const SimilarNone();
}

/// 404: the seed is unknown, revoked or no longer eligible.
final class SimilarSeedUnavailable extends SimilarOutcome {
  const SimilarSeedUnavailable();
}

/// Offline, server fault, feature off or signed out.
final class SimilarFailed extends SimilarOutcome {
  const SimilarFailed();
}

/// "More like this" for a shared song: `GET /v1/wave/candidates?seed_asset_id`.
/// Only shared candidates exist on this path. Results are shaped as playable
/// shared songs and remembered (display data only) so a restart can show the
/// queue items again.
class SimilarSharedService {
  SimilarSharedService({
    required OwlSonic2Api api,
    required AccountScope scope,
    required SharedPlayableSnapshotStore snapshots,
    required bool Function() isEnabled,
    Set<String> Function()? blockedIds,
    this.limit = 12,
  }) : _api = api,
       _scope = scope,
       _snapshots = snapshots,
       _isEnabled = isEnabled,
       _blockedIds = blockedIds;

  final OwlSonic2Api _api;
  final AccountScope _scope;
  final SharedPlayableSnapshotStore _snapshots;
  final bool Function() _isEnabled;
  final Set<String> Function()? _blockedIds;
  final int limit;

  bool get isAvailable => _isEnabled() && _scope.ownerKey != null;

  /// Persists display snapshots for [items] before they are queued.
  Future<void> saveSnapshotsFor(Iterable<SharedPlayable> items) async {
    for (final item in items) {
      await _snapshots.save(item);
    }
  }

  Future<SimilarOutcome> find(String seedAssetId) async {
    final work = _scope.begin();
    if (work == null || !_isEnabled()) return const SimilarFailed();
    final WavePage? page;
    try {
      page = await work.guard(
        () => _api.waveCandidates(
          seedAssetId: seedAssetId,
          kinds: const {'shared'},
          limit: limit,
        ),
      );
    } on OwlSonicApiException catch (error) {
      // 404 with the shared-asset code: the seed. Any other 404 is the route
      // being off.
      if (error.statusCode == 404 && error.code == 'SHARED_ASSET_NOT_FOUND') {
        return const SimilarSeedUnavailable();
      }
      return const SimilarFailed();
    } on Object {
      return const SimilarFailed();
    }
    // The account changed while waiting: nothing is shown for the old one.
    if (page == null) return const SimilarFailed();
    if (page.seed?.status == WaveSeedStatus.seedNotAnalyzed) {
      return const SimilarSeedNotAnalyzed();
    }
    final blocked = _blockedIds?.call() ?? const <String>{};
    final songs = <SimilarSong>[];
    for (final c in page.items) {
      if (c.kind != WaveRefKind.sharedAsset ||
          c.availability != WaveAvailability.sharedReady) {
        continue;
      }
      final playable = SharedPlayable.asset(
        assetId: c.id,
        title: c.title,
        artists: c.artists,
        duration: c.durationMs == null
            ? null
            : Duration(milliseconds: c.durationMs!),
        artworkUrl: c.hasArtwork ? cloudArtworkUri(c.id) : null,
      );
      if (blocked.contains(playable.ref.storageKey) || blocked.contains(c.id)) {
        continue;
      }
      songs.add(SimilarSong(playable, c.similarity));
    }
    if (songs.isEmpty) return const SimilarNone();
    try {
      await saveSnapshotsFor(songs.map((s) => s.playable));
    } on Object {
      return const SimilarFailed();
    }
    return SimilarFound(songs);
  }
}
