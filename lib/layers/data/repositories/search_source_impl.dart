import 'package:dio/dio.dart';
import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/core/network/retry_policy.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/data/datasources/remote/soundcloud_track_source.dart';
import 'package:owlsonic/layers/data/datasources/remote/youtube_track_source.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/repositories/search_source.dart';

class SearchSourceImpl implements SearchSource {
  final SoundcloudTrackSource _soundcloudTrackSource;
  final YoutubeTrackSource? _youtubeTrackSource;
  final Dio _dio;
  final RetryPolicy _retryPolicy;

  SearchSourceImpl({
    required SoundcloudTrackSource soundcloudTrackSource,
    YoutubeTrackSource? youtubeTrackSource,
    Dio? dio,
    RetryPolicy? retryPolicy,
  }) : _soundcloudTrackSource = soundcloudTrackSource,
       _youtubeTrackSource = youtubeTrackSource,
       _dio =
           dio ??
           Dio(
             BaseOptions(
               connectTimeout: const Duration(seconds: 10),
               receiveTimeout: const Duration(seconds: 20),
               sendTimeout: const Duration(seconds: 10),
             ),
           ),
       _retryPolicy = retryPolicy ?? RetryPolicy();

  final Map<String, ({Future<List<TrackPreview>?> future, DateTime at})>
  _youtubeCache = {};

  Future<List<TrackPreview>?> _fetchYoutubeCached(String query) {
    final youtube = _youtubeTrackSource;
    if (youtube == null) return Future.value(null);
    final key = query.trim().toLowerCase();
    final existing = _youtubeCache[key];
    if (existing != null &&
        DateTime.now().difference(existing.at) < const Duration(seconds: 60)) {
      return existing.future;
    }
    if (_youtubeCache.length >= 64) {
      _youtubeCache.remove(_youtubeCache.keys.first);
    }
    final fut = youtube
        .search(query)
        .then<List<TrackPreview>?>(
          (videos) => videos.map(youtube.previewFromVideo).toList(),
        )
        .catchError((Object _) => null);
    _youtubeCache[key] = (future: fut, at: DateTime.now());
    return fut;
  }

  @override
  Future<List<TrackPreview>> searchFastTrack(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return const [];
    // Start YouTube search in background right away so fallback costs 0 extra wait.
    final ytFuture = _fetchYoutubeCached(trimmed);
    final scFull = await searchSoundCloud(
      trimmed,
      limit: 12,
      onlyFullStream: true,
    ).catchError((Object _) => const <TrackPreview>[]);
    if (scFull.isNotEmpty) {
      return scFull;
    }
    final yt = await ytFuture;
    return yt ?? const [];
  }

  @override
  Future<List<TrackPreview>> searchExternal(
    String query, {
    int offset = 0,
  }) async {
    final youtube = _youtubeTrackSource;
    if (offset == 0 && youtube != null) {
      final parts = await Future.wait<List<TrackPreview>?>([
        searchSoundCloud(query, limit: 30, offset: offset)
            .then<List<TrackPreview>?>((tracks) => tracks)
            .catchError((Object _) => null),
        _fetchYoutubeCached(query),
      ]);
      if (parts.every((part) => part == null)) {
        throw const RemoteServiceFailure('Online search');
      }
      return [for (final part in parts) ...?part];
    }
    return searchSoundCloud(query, limit: 30, offset: offset);
  }

  /// Searches SoundCloud tracks only (never YouTube or Spotify).
  ///
  /// When [onlyFullStream] is true (used by cross-source audio fallbacks), Go+
  /// 30-second previews and blocked tracks are strictly excluded. When false
  /// and YouTube fallback is available, Go+ tracks are surfaced in search with
  /// their real `full_duration` and `publisher_metadata` so importing or
  /// previewing them resolves full audio via YouTube.
  Future<List<TrackPreview>> searchSoundCloud(
    String query, {
    int limit = 10,
    int offset = 0,
    bool onlyFullStream = false,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty || limit <= 0) return const [];
    final allowYoutubeFallback = !onlyFullStream && _youtubeTrackSource != null;
    try {
      var clientId = await _soundcloudTrackSource.getClientId();
      late Response<dynamic> response;
      try {
        response = await _searchRequest(trimmed, offset, limit, clientId);
      } on DioException catch (error) {
        if (error.response?.statusCode != 401 &&
            error.response?.statusCode != 403) {
          rethrow;
        }
        clientId = await _soundcloudTrackSource.getClientId(forceRefresh: true);
        response = await _searchRequest(trimmed, offset, limit, clientId);
      }

      if (response.statusCode != 200) {
        throw RemoteServiceFailure(
          'SoundCloud search',
          statusCode: response.statusCode,
        );
      }

      final data = response.data;
      if (data is! Map<String, dynamic>) {
        return [];
      }

      final collection = (data['collection'] as List<dynamic>?) ?? [];
      return collection
          .whereType<Map<String, dynamic>>()
          .map(
            (json) => _mapSoundCloudTrackPreview(
              json,
              allowGoPlusFallback: allowYoutubeFallback,
            ),
          )
          .whereType<TrackPreview>()
          .take(limit)
          .toList();
    } on DioException catch (e, st) {
      await AppLogger.log(
        '[SearchSourceImpl.searchSoundCloud] DioException for query: $query, Error: ${e.message}, statusCode: ${e.response?.statusCode}, stackTrace: $st',
      );
      rethrow;
    } catch (e, st) {
      await AppLogger.log(
        '[SearchSourceImpl.searchSoundCloud] Error searching for: $query, Error: $e, stackTrace: $st',
      );
      rethrow;
    }
  }

  Future<Response<dynamic>> _searchRequest(
    String query,
    int offset,
    int limit,
    String clientId,
  ) => _retryPolicy.execute(
    () => _dio.get(
      'https://api-v2.soundcloud.com/search/tracks',
      queryParameters: {
        'q': query,
        'client_id': clientId,
        'limit': limit,
        'offset': offset,
      },
    ),
  );

  static String? upgradeArtworkUrl(String? rawUrl) {
    if (rawUrl == null || rawUrl.isEmpty) return null;
    final qIndex = rawUrl.indexOf('?');
    final fIndex = rawUrl.indexOf('#');
    var splitIndex = rawUrl.length;
    if (qIndex >= 0 && qIndex < splitIndex) splitIndex = qIndex;
    if (fIndex >= 0 && fIndex < splitIndex) splitIndex = fIndex;

    final pathPart = rawUrl.substring(0, splitIndex);
    final suffixPart = rawUrl.substring(splitIndex);
    final upgradedPath = pathPart.replaceFirstMapped(
      RegExp(r'-large(\.[A-Za-z0-9]+)$'),
      (match) => '-t500x500${match.group(1)}',
    );
    return '$upgradedPath$suffixPart';
  }

  static bool _isFullStreamPlayable(Map<String, dynamic> json) {
    final policy = json['policy']?.toString().toUpperCase();
    if (policy == 'SNIP' || policy == 'BLOCK') return false;
    if (json['streamable'] == false) return false;

    final access = json['access']?.toString().toLowerCase();
    if (access == 'preview' || access == 'blocked') return false;

    final duration = json['duration'];
    final fullDuration = json['full_duration'];
    if (duration is int &&
        fullDuration is int &&
        fullDuration > 0 &&
        duration < fullDuration &&
        duration <= 35000) {
      return false;
    }

    final isSubHighTier =
        json['monetization_model']?.toString().toUpperCase() == 'SUB_HIGH_TIER';

    if (!json.containsKey('media')) {
      return !isSubHighTier;
    }

    final media = json['media'];
    if (media is! Map) return false;
    final transcodings = media['transcodings'];
    if (transcodings is! List || transcodings.isEmpty) return false;

    final hasFullTranscoding = transcodings.any((raw) {
      if (raw is! Map) return false;
      if (raw['snipped'] == true) return false;
      final url = raw['url'];
      if (url is! String || url.trim().isEmpty) return false;
      final lowerPath =
          Uri.tryParse(url)?.path.toLowerCase() ?? url.toLowerCase();
      if (lowerPath.contains('/preview/')) return false;
      final preset = raw['preset']?.toString().toLowerCase();
      if (preset != null && preset.contains('preview')) return false;
      final format = raw['format'];
      if (format is Map) {
        final protocol = format['protocol']?.toString().toLowerCase();
        if (protocol != 'progressive' && protocol != 'hls') return false;
      }
      return true;
    });

    if (!hasFullTranscoding) return false;
    if (isSubHighTier && access != null && access != 'playable') return false;
    return true;
  }

  static bool _isGoPlusOrRestrictedCandidate(Map<String, dynamic> json) {
    final policy = json['policy']?.toString().toUpperCase();
    final access = json['access']?.toString().toLowerCase();
    final isSubHighTier =
        json['monetization_model']?.toString().toUpperCase() == 'SUB_HIGH_TIER';
    final duration = json['duration'];
    final fullDuration = json['full_duration'];
    final effectiveDuration = (fullDuration is int && fullDuration > 0)
        ? fullDuration
        : duration;
    if (effectiveDuration is! int || effectiveDuration <= 0) return false;
    if (policy == 'SNIP' ||
        policy == 'BLOCK' ||
        access == 'preview' ||
        access == 'blocked' ||
        isSubHighTier) {
      return true;
    }
    if (duration is int &&
        fullDuration is int &&
        duration < fullDuration &&
        duration <= 35000) {
      return true;
    }
    final media = json['media'];
    final transcodings = media is Map ? media['transcodings'] : null;
    if (transcodings is List && transcodings.isNotEmpty) {
      final hasEncryptedOrSnipped = transcodings.any((raw) {
        if (raw is! Map) return false;
        if (raw['snipped'] == true) return true;
        final format = raw['format'];
        final protocol = format is Map
            ? format['protocol']?.toString().toLowerCase()
            : null;
        return protocol != null && protocol.contains('encrypted');
      });
      if (hasEncryptedOrSnipped) return true;
    }
    return false;
  }

  static int? _extractYear(Map<String, dynamic> json) {
    for (final key in ['release_date', 'display_date', 'created_at']) {
      final value = json[key];
      if (value is! String || value.isEmpty) continue;
      final year = int.tryParse(value.split('-').first);
      if (year != null) return year;
    }
    return null;
  }

  TrackPreview? _mapSoundCloudTrackPreview(
    Map<String, dynamic> json, {
    bool allowGoPlusFallback = false,
  }) {
    try {
      final fullStream = _isFullStreamPlayable(json);
      final playable =
          fullStream ||
          (allowGoPlusFallback && _isGoPlusOrRestrictedCandidate(json));
      if (!playable) return null;
      if (fullStream) {
        _soundcloudTrackSource.rememberTrackPayload(json);
      }

      final user = json['user'] as Map<String, dynamic>?;
      final publisher = json['publisher_metadata'];
      final publisherArtist = publisher is Map
          ? publisher['artist']?.toString().trim()
          : null;
      final publisherAlbum = publisher is Map
          ? publisher['album_title']?.toString().trim()
          : null;
      final rawArtwork =
          (json['artwork_url'] ??
                  json['calculated_artwork_url'] ??
                  user?['avatar_url'])
              ?.toString();
      final artworkUrl = upgradeArtworkUrl(rawArtwork);
      final permalinkUrl = json['permalink_url'] as String?;
      final id = json['id']?.toString();
      if (id == null || permalinkUrl == null || permalinkUrl.isEmpty) {
        return null;
      }

      final username = user?['username'] as String?;
      final artist = (publisherArtist != null && publisherArtist.isNotEmpty)
          ? publisherArtist
          : (username != null && username.trim().isNotEmpty
                ? username.trim()
                : 'Unknown artist');
      final album = (publisherAlbum != null && publisherAlbum.isNotEmpty)
          ? publisherAlbum
          : json['genre'] as String?;
      final fullDuration = json['full_duration'];
      final duration = json['duration'];
      final durationMs = (fullDuration is int && fullDuration > 0)
          ? fullDuration
          : (duration is int && duration > 0 ? duration : 0);

      return TrackPreview(
        urlFile: '',
        id: id,
        title: json['title'] as String? ?? 'Unknown track',
        artist: artist,
        artistId: user?['id'] == null
            ? null
            : 'soundcloud:artist:${user!['id']}',
        album: album,
        artworkUrl: artworkUrl,
        duration: Duration(milliseconds: durationMs),
        source: SourceType.soundcloud,
        originalUrl: permalinkUrl,
        year: _extractYear(json),
      );
    } catch (e, st) {
      AppLogger.log(
        '[SearchSourceImpl._mapSoundCloudTrackPreview] Error mapping JSON: Error: $e, stackTrace: $st',
      );
      return null;
    }
  }
}
