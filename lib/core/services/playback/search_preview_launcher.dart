import 'dart:async';
import 'dart:io';

import 'package:owlsonic/core/services/audio_player/ranged_provider_audio_source.dart';
import 'package:owlsonic/core/services/playback/shared_playback_launcher.dart';
import 'package:owlsonic/layers/data/datasources/local/shared_playable/shared_playable_snapshot_store.dart';
import 'package:owlsonic/layers/domain/entities/playable_ref.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:path/path.dart' as p;

class SearchPreviewLaunch {
  const SearchPreviewLaunch(this.track, this.source);
  final Track? track;
  final String? source;
}

/// Resolves an online result without saving it. An existing local copy wins,
/// followed by OwlSonic's verified stream and then the media provider.
class SearchPreviewLauncher {
  const SearchPreviewLauncher({
    required this.tracks,
    required this.shared,
    required this.snapshots,
    required this.providerStreams,
    required this.appDir,
    this.fileExists,
    this.streamCache,
    this.resolveFallbackMedia,
  });

  final TrackRepository tracks;
  final SharedPlaybackLauncher shared;
  final SharedPlayableSnapshotStore snapshots;
  final Map<String, ProviderStreamResolver> providerStreams;
  final String appDir;
  final Future<bool> Function(String path)? fileExists;
  final ProviderStreamCache? streamCache;
  final Future<MediaLocator?> Function(TrackPreview preview)?
  resolveFallbackMedia;

  /// Pre-warms [ProviderStreamCache] in the background (e.g. on row hover or
  /// album open) so clicking Play starts immediately with zero network wait.
  void warm(TrackPreview preview) {
    final media = preview.media;
    final type = media?.type ?? preview.source;
    final provider = switch (type) {
      SourceType.youtube => 'youtube',
      SourceType.soundcloud => 'soundcloud',
      _ => null,
    };
    if (provider == null) return;
    final id = media?.id ?? preview.id;
    final resolver = providerStreams[provider];
    if (resolver == null) return;
    final cache = streamCache ?? ProviderStreamCache.shared;
    if (cache.peek(resolver, id) != null) return;
    unawaited(cache.acquire(resolver, id).catchError((Object _) => null));
  }

  Future<SearchPreviewLaunch> prepare(TrackPreview preview) async {
    final existing = await tracks.getTrackById(preview.id);
    if (existing?.filePath != null &&
        existing!.source.type == preview.source &&
        await (fileExists ?? ((path) => File(path).exists()))(
          p.join(appDir, existing.filePath!),
        )) {
      return SearchPreviewLaunch(existing, 'local');
    }

    final sharedPlayable = SharedPlayable(
      provider: preview.source.name,
      providerTrackId: preview.id,
      title: preview.title,
      artists: [preview.artist],
      album: preview.album,
      duration: preview.duration,
      artworkUrl: preview.artworkUrl,
    );

    final sharedFuture = shared.prepare(
      sharedPlayable,
      within: const Duration(milliseconds: 280),
    );

    // Give in-memory cache / fast local answers a 50ms head start so verified
    // OwlSonic streams win without touching provider APIs; if the server check
    // is still in flight over the network after 50ms, start provider stream
    // acquisition IN PARALLEL so we never add backend latency onto cold plays.
    final quickShared = await Future.any<SharedLaunch?>([
      sharedFuture,
      Future<SharedLaunch?>.delayed(
        const Duration(milliseconds: 50),
        () => null,
      ),
    ]);
    if (quickShared is SharedReady) {
      return SearchPreviewLaunch(quickShared.track, 'OwlSonic');
    }

    final providerFuture = _acquireProviderStream(preview);
    if (quickShared == null) {
      final eventualShared = await sharedFuture;
      if (eventualShared is SharedReady) {
        return SearchPreviewLaunch(eventualShared.track, 'OwlSonic');
      }
    }

    final resolved = await providerFuture;
    if (resolved == null) {
      return const SearchPreviewLaunch(null, null);
    }

    final display = SharedPlayable(
      provider: resolved.provider,
      providerTrackId: resolved.id,
      title: preview.title,
      artists: [preview.artist],
      album: preview.album,
      duration: preview.duration,
      artworkUrl: preview.artworkUrl,
    );
    await snapshots.saveDirect(display);
    return SearchPreviewLaunch(
      display.toTrackForKey(
        DirectProviderItemRef.of(resolved.provider, resolved.id).storageKey,
      ),
      resolved.provider,
    );
  }

  Future<({String provider, String id})?> _acquireProviderStream(
    TrackPreview preview,
  ) async {
    final media = preview.media;
    var type = media?.type ?? preview.source;
    var provider = switch (type) {
      SourceType.youtube => 'youtube',
      SourceType.soundcloud => 'soundcloud',
      _ => null,
    };
    if (provider == null) return null;
    var id = media?.id ?? preview.id;
    var resolver = providerStreams[provider];
    final cache = streamCache ?? ProviderStreamCache.shared;
    var handle = resolver == null ? null : await cache.acquire(resolver, id);
    if (handle == null &&
        media == null &&
        preview.source == SourceType.soundcloud &&
        resolveFallbackMedia != null) {
      final fallback = await resolveFallbackMedia!(preview);
      if (fallback != null && fallback.type == SourceType.youtube) {
        type = SourceType.youtube;
        provider = 'youtube';
        id = fallback.id;
        resolver = providerStreams['youtube'];
        handle = resolver == null ? null : await cache.acquire(resolver, id);
      }
    }
    if (handle == null) return null;
    return (provider: provider, id: id);
  }
}
