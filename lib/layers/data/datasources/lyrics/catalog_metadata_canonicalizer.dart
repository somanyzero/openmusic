import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:owlsonic/layers/domain/repositories/lyrics_provider.dart';
import 'package:owlsonic/layers/domain/services/lyrics_track_matcher.dart';

class CanonicalTrackMetadata {
  const CanonicalTrackMetadata({
    required this.title,
    required this.artist,
    this.album,
    this.collectionId,
    this.artworkUrl,
    this.durationMs,
  });

  final String title;
  final String artist;
  final String? album;
  final String? collectionId;
  final String? artworkUrl;
  final int? durationMs;
}

/// Resolves clean official `(title, artist, album)` metadata via public catalog
/// search (iTunes Search API with Deezer fallback) when a YouTube or SoundCloud
/// import carries uploader handles, missing album fields, or noisy titles.
class CatalogMetadataCanonicalizer {
  CatalogMetadataCanonicalizer({
    Dio? dio,
    LyricsTrackMatcher matcher = const LyricsTrackMatcher(),
    this.timeout = const Duration(seconds: 6),
  }) : _dio =
           dio ??
           Dio(
             BaseOptions(
               connectTimeout: timeout,
               receiveTimeout: timeout,
               sendTimeout: timeout,
             ),
           ),
       _matcher = matcher;

  final Dio _dio;
  final LyricsTrackMatcher _matcher;
  final Duration timeout;

  final Map<String, CanonicalTrackMetadata?> _cache = {};

  Future<CanonicalTrackMetadata?> resolve({
    required String title,
    required List<String> artists,
    Duration? duration,
  }) async {
    final probeRequest = LyricsRequest(
      trackId: '_probe',
      title: title,
      artists: artists,
      duration: duration,
    );
    final candidate = _matcher.buildSearchCandidate(probeRequest);
    if (candidate.title.isEmpty) return null;

    final cacheKey =
        '${candidate.title.toLowerCase()}|${candidate.artist.toLowerCase()}|${duration?.inSeconds ?? 0}';
    if (_cache.containsKey(cacheKey)) return _cache[cacheKey];

    CanonicalTrackMetadata? found = await _lookupItunes(
      candidate: candidate,
      duration: duration,
    );
    found ??= await _lookupDeezer(candidate: candidate, duration: duration);

    if (_cache.length >= 256) {
      _cache.remove(_cache.keys.first);
    }
    _cache[cacheKey] = found;
    return found;
  }

  Future<CanonicalTrackMetadata?> _lookupItunes({
    required LyricsSearchCandidate candidate,
    Duration? duration,
  }) async {
    final queries = <String>[
      if (candidate.artist.isNotEmpty)
        '${candidate.artist} ${candidate.title}'
      else
        candidate.title,
    ];

    for (final term in queries) {
      try {
        final response = await _dio.get<dynamic>(
          'https://itunes.apple.com/search',
          queryParameters: {'term': term, 'entity': 'song', 'limit': 8},
          options: Options(
            responseType: ResponseType.plain,
            validateStatus: (s) => s != null && s >= 200 && s < 300,
          ),
        );
        final raw = response.data;
        final decoded = raw is String ? jsonDecode(raw) : raw;
        if (decoded is! Map) continue;
        final results = decoded['results'];
        if (results is! List || results.isEmpty) continue;

        final picked = _pickBestCatalogHit(
          results.whereType<Map>().map(
            (m) => CanonicalTrackMetadata(
              title: (m['trackName'] as String? ?? '').trim(),
              artist: (m['artistName'] as String? ?? '').trim(),
              album: (m['collectionName'] as String?)?.trim(),
              collectionId: m['collectionId']?.toString(),
              artworkUrl: (m['artworkUrl100'] as String?)?.replaceAll(
                '100x100bb',
                '600x600bb',
              ),
              durationMs: (m['trackTimeMillis'] as num?)?.toInt(),
            ),
          ),
          candidate: candidate,
          duration: duration,
        );
        if (picked != null) return picked;
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  Future<CanonicalTrackMetadata?> _lookupDeezer({
    required LyricsSearchCandidate candidate,
    Duration? duration,
  }) async {
    final term = candidate.artist.isNotEmpty
        ? '${candidate.artist} ${candidate.title}'
        : candidate.title;
    try {
      final response = await _dio.get<dynamic>(
        'https://api.deezer.com/search',
        queryParameters: {'q': term, 'limit': 8},
        options: Options(
          responseType: ResponseType.json,
          validateStatus: (s) => s != null && s >= 200 && s < 300,
        ),
      );
      final data = response.data;
      if (data is! Map || data['data'] is! List) return null;
      final hits = (data['data'] as List).whereType<Map>().map((m) {
        final artistMap = m['artist'];
        final albumMap = m['album'];
        final durSec = (m['duration'] as num?)?.toInt();
        return CanonicalTrackMetadata(
          title: (m['title'] as String? ?? '').trim(),
          artist: artistMap is Map
              ? (artistMap['name'] as String? ?? '').trim()
              : '',
          album: albumMap is Map
              ? (albumMap['title'] as String?)?.trim()
              : null,
          collectionId: albumMap is Map ? albumMap['id']?.toString() : null,
          artworkUrl: albumMap is Map
              ? (albumMap['cover_xl'] as String?) ??
                    (albumMap['cover_big'] as String?)
              : null,
          durationMs: durSec == null ? null : durSec * 1000,
        );
      });
      return _pickBestCatalogHit(
        hits,
        candidate: candidate,
        duration: duration,
      );
    } catch (_) {
      return null;
    }
  }

  CanonicalTrackMetadata? _pickBestCatalogHit(
    Iterable<CanonicalTrackMetadata> hits, {
    required LyricsSearchCandidate candidate,
    Duration? duration,
  }) {
    final targetTitle = _norm(_matcher.stripBenignTitleNoise(candidate.title));
    final targetArtist = _norm(candidate.artist);
    final targetMs = duration?.inMilliseconds ?? 0;

    CanonicalTrackMetadata? best;
    var bestScore = 0.0;

    for (final hit in hits) {
      if (hit.title.isEmpty || hit.artist.isEmpty) continue;
      final hitTitle = _norm(_matcher.stripBenignTitleNoise(hit.title));
      if (hitTitle != targetTitle) continue;

      final hitArtist = _norm(hit.artist);
      final artistMatches =
          targetArtist.isEmpty || _artistsCompatible(targetArtist, hitArtist);
      // Never swap a known artist for a completely different artist just
      // because another song happens to share the same title and duration.
      if (!artistMatches) continue;

      if (targetMs > 0 && (hit.durationMs ?? 0) > 0) {
        final delta = (targetMs - hit.durationMs!).abs();
        if (delta > 6000) continue;
      }

      var score = 0.70;
      if (targetMs > 0 && (hit.durationMs ?? 0) > 0) {
        final delta = (targetMs - hit.durationMs!).abs();
        score += (1.0 - (delta / 6000.0)).clamp(0.0, 1.0) * 0.20;
      }
      if (targetArtist.isNotEmpty) {
        score += 0.10;
      }
      if (score > bestScore) {
        bestScore = score;
        best = hit;
      }
    }
    return best;
  }

  static bool _artistsCompatible(String target, String hit) {
    if (hit == target || hit.contains(target) || target.contains(hit)) {
      return true;
    }
    final targetTokens = target
        .split(' ')
        .where((t) => t.length >= 3)
        .toSet();
    final hitTokens = hit.split(' ').where((t) => t.length >= 3).toSet();
    if (targetTokens.isEmpty || hitTokens.isEmpty) return false;
    final overlap = targetTokens.intersection(hitTokens).length;
    return overlap > 0 && overlap * 2 >= targetTokens.length;
  }

  static String _norm(String value) => value
      .toLowerCase()
      .replaceAll('ё', 'е')
      .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}
