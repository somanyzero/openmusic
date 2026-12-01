import 'dart:async';
import 'dart:convert';

import 'package:owlsonic/core/services/audio_player/ranged_provider_audio_source.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/repositories/search_source.dart';

/// Lazily resolves an imported catalog track (e.g. from Spotify or Yandex Music
/// before background R2 hydration finishes) into a live SoundCloud or YouTube
/// stream when `just_audio` begins buffering that queue slot.
class CatalogQueryStreamResolver implements ProviderStreamResolver {
  CatalogQueryStreamResolver({
    required SearchSource searchSource,
    required Map<String, ProviderStreamResolver> delegates,
    this.onResolvedMedia,
    this.onTrackPlayed,
  }) : _searchSource = searchSource,
       _delegates = delegates;

  static const providerName = 'catalog_query';

  final SearchSource _searchSource;
  final Map<String, ProviderStreamResolver> _delegates;
  final void Function(String trackId, MediaLocator media)? onResolvedMedia;
  final void Function(String trackId)? onTrackPlayed;

  final Map<String, ({String provider, String providerTrackId})> _memo = {};

  static String encodePayload({
    required String trackId,
    required String query,
    required int durationMs,
  }) => base64Url.encode(
    utf8.encode(
      jsonEncode({
        't': trackId,
        'q': query,
        'd': durationMs,
      }),
    ),
  );

  static ({String trackId, String query, int durationMs})? decodePayload(
    String encoded,
  ) {
    try {
      final padded = base64Url.normalize(encoded);
      final map = jsonDecode(utf8.decode(base64Url.decode(padded)));
      if (map is! Map) return null;
      final trackId = map['t']?.toString() ?? '';
      final query = map['q']?.toString() ?? '';
      final durationMs = (map['d'] as num?)?.toInt() ?? 0;
      if (query.trim().isEmpty) return null;
      return (trackId: trackId, query: query, durationMs: durationMs);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<ProviderStreamHandle?> acquire(String providerTrackId) async {
    final decoded = decodePayload(providerTrackId);
    if (decoded == null) return null;

    if (decoded.trackId.isNotEmpty) {
      onTrackPlayed?.call(decoded.trackId);
    }

    final cached = _memo[providerTrackId];
    if (cached != null) {
      final delegate = _delegates[cached.provider];
      if (delegate != null) {
        final handle = await delegate.acquire(cached.providerTrackId);
        if (handle != null) return handle;
      }
    }

    var candidates = await _searchSource.searchFastTrack(decoded.query);
    if (candidates.isEmpty) {
      candidates = await _searchSource.searchExternal(decoded.query);
    }
    if (candidates.isEmpty) return null;

    final chosen = pickBestMatch(candidates, decoded.durationMs);
    if (chosen == null) return null;

    final media = _extractMedia(chosen);
    if (media == null) return null;
    final providerKey = media.type.name;
    final delegate = _delegates[providerKey];
    if (delegate == null) return null;

    final handle = await delegate.acquire(media.id);
    if (handle != null) {
      _memo[providerTrackId] = (
        provider: providerKey,
        providerTrackId: media.id,
      );
      if (decoded.trackId.isNotEmpty) {
        onResolvedMedia?.call(decoded.trackId, media);
      }
      return handle;
    }

    // Fallback to full search if fast SoundCloud preview was geo-blocked/GO+.
    final full = await _searchSource.searchExternal(decoded.query);
    for (final alt in full) {
      final altMedia = _extractMedia(alt);
      if (altMedia == null ||
          (altMedia.type == media.type && altMedia.id == media.id)) {
        continue;
      }
      final altDelegate = _delegates[altMedia.type.name];
      if (altDelegate == null) continue;
      final altHandle = await altDelegate.acquire(altMedia.id);
      if (altHandle != null) {
        _memo[providerTrackId] = (
          provider: altMedia.type.name,
          providerTrackId: altMedia.id,
        );
        if (decoded.trackId.isNotEmpty) {
          onResolvedMedia?.call(decoded.trackId, altMedia);
        }
        return altHandle;
      }
    }
    return null;
  }

  static TrackPreview? pickBestMatch(
    List<TrackPreview> candidates,
    int targetDurationMs,
  ) {
    if (candidates.isEmpty) return null;
    if (targetDurationMs <= 0) return candidates.first;
    TrackPreview? best;
    int? bestDiff;
    for (final c in candidates) {
      final dur = c.duration?.inMilliseconds;
      if (dur == null || dur <= 0) continue;
      // Skip 30-second SoundCloud GO+ snippets when full track is >45s.
      if (targetDurationMs > 45000 && dur <= 31500) continue;
      final diff = (dur - targetDurationMs).abs();
      if (bestDiff == null || diff < bestDiff) {
        best = c;
        bestDiff = diff;
      }
      if (diff <= 3500) return c;
    }
    return best ?? candidates.first;
  }

  static MediaLocator? _extractMedia(TrackPreview p) {
    if (p.media != null &&
        (p.media!.type == SourceType.soundcloud ||
            p.media!.type == SourceType.youtube) &&
        p.media!.id.isNotEmpty) {
      return p.media;
    }
    if ((p.source == SourceType.soundcloud || p.source == SourceType.youtube) &&
        p.id.isNotEmpty) {
      return MediaLocator(type: p.source, id: p.id, url: p.originalUrl);
    }
    return null;
  }
}
