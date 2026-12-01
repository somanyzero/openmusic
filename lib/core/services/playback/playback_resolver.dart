import 'package:owlsonic/layers/domain/entities/playable_ref.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:path/path.dart' as p;

enum PlayableKind {
  /// A file under the app directory (local import, offline copy).
  localFile,

  /// An OwlSonic cloud track. The cloud selector still decides per request:
  /// local file -> cached/offline audio -> signed URL.
  cloudLazy,

  /// A provider song played from its verified OwlSonic shared stream. The URL
  /// is resolved from the provider identity when the engine reads, renewed
  /// when it expires, and never stored.
  sharedStream,

  /// Audio is resolved from the provider identity on each playback.
  providerStream,
}

enum UnplayableReason {
  missingFilePath,
  sharedPlaybackUnavailable,
  providerPlaybackUnavailable,
}

class ResolvedPlayable {
  const ResolvedPlayable({
    required this.track,
    required this.kind,
    this.localPath,
    this.cloudTrackId,
    this.providerItem,
    this.directItem,
    this.assetItem,
  });

  final Track track;
  final PlayableKind kind;

  /// Absolute path; null only for a [PlayableKind.cloudLazy] track that has no
  /// file of its own.
  final String? localPath;
  final String? cloudTrackId;

  /// The identity a [PlayableKind.sharedStream] item is resolved by.
  final ProviderItemRef? providerItem;
  final DirectProviderItemRef? directItem;

  /// The shared asset a [PlayableKind.sharedStream] item is resolved by when it
  /// has no provider identity (a Home or Wave item).
  final SharedAssetRef? assetItem;
}

sealed class PlaybackResolution {
  const PlaybackResolution();
}

class Resolved extends PlaybackResolution {
  const Resolved(this.playable);
  final ResolvedPlayable playable;
}

class Unplayable extends PlaybackResolution {
  const Unplayable(this.trackId, this.reason);
  final String trackId;
  final UnplayableReason reason;
}

/// Classifies a [Track] by the current sources only (local file, cloud
/// cache/offline, cloud signed URL). It is synchronous and does no I/O: cloud
/// tracks stay lazy, so a signed URL is requested only when the engine reads
/// the audio, never for a whole queue up front.
class PlaybackResolver {
  const PlaybackResolver({
    required this.appDir,
    required this.cloudEnabled,
    this.sharedEnabled = false,
    this.pendingCatalogStreamsEnabled = false,
    this.supportedDirectProviders,
  });

  final String appDir;

  /// True when a cloud selector backs the player. Without one a cloud track
  /// can only play from its own file, as before.
  final bool cloudEnabled;

  /// True when a shared-stream locator backs the player. Without one a
  /// provider item cannot be played (and is never invented as a file).
  final bool sharedEnabled;

  /// True when pending connected-account tracks (`filePath == null`, not yet
  /// uploaded to OwlSonic Cloud, carrying a `source.media` locator) may stream
  /// via the direct provider proxy while awaiting background R2 hydration.
  final bool pendingCatalogStreamsEnabled;

  /// Optional allow-list of direct provider stream resolvers configured on the
  /// player (for example `{'youtube', 'soundcloud', 'catalog_query'}`).
  final Set<String>? supportedDirectProviders;

  PlaybackResolution resolve(Track track) {
    final directItem = track.directProviderItemRef;
    if (directItem != null) {
      if (supportedDirectProviders != null &&
          !supportedDirectProviders!.contains(directItem.provider)) {
        return Unplayable(
          track.id,
          UnplayableReason.providerPlaybackUnavailable,
        );
      }
      return Resolved(
        ResolvedPlayable(
          track: track,
          kind: PlayableKind.providerStream,
          directItem: directItem,
        ),
      );
    }
    final providerItem = track.providerItemRef;
    final assetItem = track.sharedAssetRef;
    if (providerItem != null || assetItem != null) {
      return sharedEnabled
          ? Resolved(
              ResolvedPlayable(
                track: track,
                kind: PlayableKind.sharedStream,
                providerItem: providerItem,
                assetItem: assetItem,
              ),
            )
          : Unplayable(track.id, UnplayableReason.sharedPlaybackUnavailable);
    }
    final relative = track.filePath;
    final path = relative == null ? null : p.join(appDir, relative);
    if (track.isCloudTrack && cloudEnabled) {
      return Resolved(
        ResolvedPlayable(
          track: track,
          kind: PlayableKind.cloudLazy,
          localPath: path,
          cloudTrackId: track.id,
        ),
      );
    }
    if (path == null) {
      final media = track.source.media;
      if (pendingCatalogStreamsEnabled &&
          media != null &&
          media.id.isNotEmpty) {
        final String? mappedProvider = switch (media.type) {
          SourceType.soundcloud => 'soundcloud',
          SourceType.youtube => 'youtube',
          SourceType.spotify ||
          SourceType.unknown
              when media.url.startsWith('owlsonic-catalog://') =>
            'catalog_query',
          _ => null,
        };
        if (mappedProvider != null) {
          if (supportedDirectProviders != null &&
              !supportedDirectProviders!.contains(mappedProvider)) {
            return Unplayable(
              track.id,
              UnplayableReason.providerPlaybackUnavailable,
            );
          }
          return Resolved(
            ResolvedPlayable(
              track: track,
              kind: PlayableKind.providerStream,
              directItem: DirectProviderItemRef.of(mappedProvider, media.id),
            ),
          );
        }
      }
      return Unplayable(track.id, UnplayableReason.missingFilePath);
    }
    return Resolved(
      ResolvedPlayable(
        track: track,
        kind: PlayableKind.localFile,
        localPath: path,
      ),
    );
  }
}
