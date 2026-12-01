import 'package:owlsonic/core/services/playback/shared_source_resolver.dart';
import 'package:owlsonic/layers/data/datasources/local/shared_playable/shared_playable_snapshot_store.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';

enum SharedUnavailableReason {
  /// The server has no verified OwlSonic audio for this song (or could not
  /// say in time): play it the provider's way.
  notAvailable,

  /// Shared playback is off for this server or nobody is signed in.
  featureOff,
}

sealed class SharedLaunch {
  const SharedLaunch();
}

/// The song has a verified shared stream: queue [track] and play it.
final class SharedReady extends SharedLaunch {
  const SharedReady(this.track);
  final Track track;
}

final class SharedUnavailable extends SharedLaunch {
  const SharedUnavailable(this.reason);
  final SharedUnavailableReason reason;
}

/// Play without saving: decides within a short budget whether a provider song
/// can play from its verified OwlSonic stream, and if so prepares the queue
/// item. It starts nothing itself - the caller adds the item to the one
/// player queue - and a late answer never changes what already plays.
class SharedPlaybackLauncher {
  SharedPlaybackLauncher({
    required SharedSourceResolver resolver,
    required SharedPlayableSnapshotStore snapshots,
    this.startBudget = const Duration(milliseconds: 700),
  }) : _resolver = resolver,
       _snapshots = snapshots;

  final SharedSourceResolver _resolver;
  final SharedPlayableSnapshotStore _snapshots;

  /// A measurable target for how long a press of Play waits for the lookup
  /// before the provider path is used; not a guarantee.
  final Duration startBudget;

  ///
  /// [within] overrides the start budget for a Play the user asked for
  /// explicitly (a shared asset has no provider path to fall back to, so a
  /// cold lookup deserves a few seconds, not 700 ms).
  Future<SharedLaunch> prepare(
    SharedPlayable playable, {
    Duration? within,
  }) async {
    final choice = await _resolver.choose(
      _refOf(playable),
      within: within ?? startBudget,
    );
    switch (choice) {
      case UseShared():
        // Remembered so a restart can show this queue item again.
        await _snapshots.save(playable);
        return SharedReady(playable.toTrack());
      case UseProvider(:final reason):
        return SharedUnavailable(
          reason == FallbackReason.featureOff ||
                  reason == FallbackReason.disabled
              ? SharedUnavailableReason.featureOff
              : SharedUnavailableReason.notAvailable,
        );
    }
  }

  /// Warms the answer for songs likely to be played soon (a visible list).
  void prefetch(Iterable<SharedPlayable> playables) =>
      _resolver.prefetch([for (final p in playables) _refOf(p)]);

  static ProviderRef _refOf(SharedPlayable p) => p.isAsset
      ? ProviderRef.asset(p.providerTrackId)
      : ProviderRef(p.provider, p.providerTrackId);
}
