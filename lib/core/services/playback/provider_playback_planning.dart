import 'package:owlsonic/core/services/playback/shared_source_resolver.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';

/// What a provider integration can do TODAY, from the code in
/// `datasources/remote/`. Nothing here is verified on a device.
class ProviderCapabilities {
  const ProviderCapabilities({
    required this.canSearch,
    required this.canDownload,
    required this.streamsBeforeDownload,
    this.note = '',
  });

  final bool canSearch;

  /// Can fetch the whole audio file into the app.
  final bool canDownload;

  /// Can play before the file is complete (direct ranged stream).
  final bool streamsBeforeDownload;
  final String note;
}

const providerCapabilities = <SourceType, ProviderCapabilities>{
  SourceType.youtube: ProviderCapabilities(
    canSearch: true,
    canDownload: true,
    streamsBeforeDownload: true,
    note:
        'direct MP4/AAC ranged stream when offered; youtube_explode + FFmpeg download fallback',
  ),
  SourceType.soundcloud: ProviderCapabilities(
    canSearch: true,
    canDownload: true,
    streamsBeforeDownload: true,
    note:
        'direct progressive MP3 stream when offered; api-v2 HLS download fallback (Go+ previews and DRM HLS refused)',
  ),
  SourceType.spotify: ProviderCapabilities(
    canSearch: false,
    canDownload: true,
    streamsBeforeDownload: false,
    note: 'metadata only; audio comes from a heuristically matched upload',
  ),
  SourceType.localFile: ProviderCapabilities(
    canSearch: false,
    canDownload: false,
    streamsBeforeDownload: false,
  ),
  SourceType.owlsonic: ProviderCapabilities(
    canSearch: false,
    canDownload: false,
    streamsBeforeDownload: false,
  ),
};

/// The provider identity a shared-stream lookup may use for [track], or null.
///
/// Only the track's OWN provider id counts. A Spotify song that was matched to
/// a YouTube upload keeps a `youtube:` content identity, but that is another
/// recording: it must never be looked up as if it were the Spotify song.
ProviderRef? providerRefOf(Track track) {
  final identity = track.contentIdentity;
  switch (track.source.type) {
    case SourceType.youtube:
      return _prefixed(identity, 'youtube');
    case SourceType.soundcloud:
      return _prefixed(identity, 'soundcloud');
    case SourceType.spotify:
      final id = _spotifyId(track.source.originalUrl);
      return id == null ? null : ProviderRef('spotify', id);
    case SourceType.localFile || SourceType.owlsonic || SourceType.unknown:
      return null;
  }
}

ProviderRef? _prefixed(String? identity, String provider) {
  final prefix = '$provider:';
  if (identity == null || !identity.startsWith(prefix)) return null;
  final id = identity.substring(prefix.length);
  return id.isEmpty ? null : ProviderRef(provider, id);
}

final _spotifyUrl = RegExp(
  r'open\.spotify\.com/(?:intl-[a-z]+/)?track/([A-Za-z0-9]+)',
);
final _spotifyUri = RegExp(r'^spotify:track:([A-Za-z0-9]+)$');

String? _spotifyId(String url) =>
    _spotifyUrl.firstMatch(url)?.group(1) ??
    _spotifyUri.firstMatch(url)?.group(1);

/// How a track will actually start. The label matters: a download-first plan
/// is shown as such, never as instant playback.
sealed class PlaybackPlan {
  const PlaybackPlan();
}

/// A file already on the device: no network involved.
final class LocalFilePlan extends PlaybackPlan {
  const LocalFilePlan();
}

/// A verified OwlSonic shared stream.
final class SharedStreamPlan extends PlaybackPlan {
  const SharedStreamPlan(this.stream);
  final SharedStream stream;
}

/// Provider audio is fetched completely first, then played from the file.
final class DownloadFirstPlan extends PlaybackPlan {
  const DownloadFirstPlan(this.provider);
  final SourceType provider;
}

/// The provider can play before the download completes (direct ranged stream).
final class ProviderStreamPlan extends PlaybackPlan {
  const ProviderStreamPlan(this.provider);
  final SourceType provider;
}

final class UnavailablePlan extends PlaybackPlan {
  const UnavailablePlan(this.reason);
  final String reason;
}

/// Cloud-first source planning for one track: local file, then a verified
/// shared stream, then the provider's own way. It only decides; acquiring
/// bytes and feeding the engine are separate steps.
class PlaybackPlanner {
  PlaybackPlanner({
    required SharedSourceResolver shared,
    required Future<bool> Function(Track track) hasLocalFile,
    Map<SourceType, ProviderCapabilities> capabilities = providerCapabilities,
  }) : _shared = shared,
       _hasLocalFile = hasLocalFile,
       _capabilities = capabilities;

  final SharedSourceResolver _shared;
  final Future<bool> Function(Track track) _hasLocalFile;
  final Map<SourceType, ProviderCapabilities> _capabilities;

  Future<PlaybackPlan> plan(Track track) async {
    if (await _hasLocalFile(track)) return const LocalFilePlan();

    final ref = providerRefOf(track);
    if (ref != null) {
      final choice = await _shared.choose(ref);
      if (choice is UseShared) return SharedStreamPlan(choice.stream);
    }

    final provider = track.source.effectiveMediaType;
    final caps = _capabilities[provider];
    if (caps == null) return UnavailablePlan('no_integration_${provider.name}');
    if (caps.streamsBeforeDownload) return ProviderStreamPlan(provider);
    if (caps.canDownload) return DownloadFirstPlan(provider);
    return UnavailablePlan('no_audio_${provider.name}');
  }
}
