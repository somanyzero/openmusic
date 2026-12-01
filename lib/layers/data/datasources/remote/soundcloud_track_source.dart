import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'package:dio/dio.dart';
import 'package:ffmpeg_kit_flutter_new_audio/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_audio/return_code.dart';
import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/core/network/retry_policy.dart';
import 'package:owlsonic/core/services/audio_player/ranged_provider_audio_source.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/core/utils/audio_file_name.dart';
import 'package:owlsonic/layers/data/datasources/remote/spotify_track_source.dart';
import 'package:owlsonic/layers/data/datasources/remote/youtube_track_source.dart';
import 'package:owlsonic/layers/domain/entities/operation_cancellation.dart';
import 'package:owlsonic/layers/domain/entities/resolved_track_input.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/repositories/track_source.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

enum _LinkKind { track, playlist, likes, artist, unsupported }

/// The transcoding chosen for download. SoundCloud is phasing out progressive
/// MP3, so HLS (AAC, MP3 or Opus) is a first-class option, not a failure.
class _SoundCloudStream {
  const _SoundCloudStream({
    required this.url,
    required this.isHls,
    required this.mimeType,
  });

  final String url;
  final bool isHls;
  final String mimeType;

  bool get isMp3 => !isHls || mimeType.contains('mpeg');
  bool get isAac => mimeType.contains('mp4');
  String get extension => isMp3 ? 'mp3' : 'm4a';
}

class SoundcloudTrackSource
    implements
        TrackSource,
        ProviderStreamResolver,
        TrackAudioFallback,
        TrackYoutubeAlternateFallback {
  SoundcloudTrackSource({
    Dio? dio,
    Dio? redirectDio,
    RetryPolicy? retryPolicy,
    YoutubeTrackSource? youtube,
    SpotifyYoutubeMatcher matcher = const SpotifyYoutubeMatcher(),
    Duration fallbackSearchSpacing = const Duration(milliseconds: 400),
  }) : _dio =
           dio ??
           Dio(
             BaseOptions(
               connectTimeout: const Duration(seconds: 10),
               receiveTimeout: const Duration(seconds: 30),
               sendTimeout: const Duration(seconds: 10),
             ),
           ),
       _redirectDio =
           redirectDio ??
           Dio(
             BaseOptions(
               followRedirects: false,
               validateStatus: (status) => status != null && status < 400,
               connectTimeout: const Duration(seconds: 10),
               receiveTimeout: const Duration(seconds: 10),
             ),
           ),
       _retryPolicy = retryPolicy ?? RetryPolicy(),
       _youtube = youtube,
       _matcher = matcher,
       _fallbackSearchSpacing = fallbackSearchSpacing;

  final Dio _dio;
  final Dio _redirectDio;
  final RetryPolicy _retryPolicy;
  final YoutubeTrackSource? _youtube;
  final SpotifyYoutubeMatcher _matcher;
  final Duration _fallbackSearchSpacing;
  DateTime _nextFallbackSearchAt = DateTime.fromMillisecondsSinceEpoch(0);
  final Map<String, ({Map<String, dynamic> data, DateTime storedAt})>
  _warmTrackPayloads = {};

  /// Caches raw SoundCloud track metadata (`media.transcodings` and
  /// `track_authorization`) already returned by search so clicking Play skips
  /// an extra `GET /tracks/{id}` network round-trip.
  void rememberTrackPayload(Map<String, dynamic> trackData) {
    final id = trackData['id']?.toString();
    if (id == null || id.isEmpty || trackData['media'] is! Map) return;
    if (!_warmTrackPayloads.containsKey(id) &&
        _warmTrackPayloads.length >= 256) {
      _warmTrackPayloads.remove(_warmTrackPayloads.keys.first);
    }
    _warmTrackPayloads[id] = (data: trackData, storedAt: DateTime.now());
  }

  Map<String, dynamic>? _peekWarmTrackPayload(String trackId) {
    final entry = _warmTrackPayloads[trackId];
    if (entry == null) return null;
    if (DateTime.now().difference(entry.storedAt) >
        const Duration(minutes: 10)) {
      _warmTrackPayloads.remove(trackId);
      return null;
    }
    return entry.data;
  }

  @override
  SourceType get sourceType => SourceType.soundcloud;

  Future<Response<dynamic>> _get(
    String url, {
    Options? options,
    CancelToken? cancelToken,
  }) {
    return _retryPolicy.execute(
      () => _dio.get(url, options: options, cancelToken: cancelToken),
    );
  }

  // Publicly visible in SoundCloud's JS bundles — not a secret.
  // Cached after first successful parse from soundcloud.com.
  static const _fallbackClientId = 'zQBXL76oebJv6L1OhUMMtNEmdG6Th0wF';
  static String? _cachedClientId;

  /// The bundled fallback goes stale; it is used for a short while only, so a
  /// single failed scrape (e.g. offline at startup) does not pin it forever.
  static DateTime? _fallbackUntil;
  static const _fallbackTtl = Duration(minutes: 5);

  static const _hosts = {
    'soundcloud.com',
    'm.soundcloud.com',
    'on.soundcloud.com',
    'snd.sc',
  };

  /// Short links that have to be expanded over the network.
  static const _shortHosts = {'on.soundcloud.com', 'snd.sc'};

  /// First path segments that are SoundCloud pages, not user names, and second
  /// segments that are profile tabs, not track slugs.
  static const _reservedPaths = {
    'albums',
    'comments',
    'discover',
    'feed',
    'followers',
    'following',
    'likes',
    'popular-tracks',
    'reposts',
    'search',
    'sets',
    'spotlight',
    'stations',
    'stream',
    'tracks',
    'upload',
    'you',
  };

  static Uri? _parse(String input) {
    final value = input.trim();
    return Uri.tryParse(value.contains('://') ? value : 'https://$value');
  }

  static String _host(Uri uri) =>
      uri.host.toLowerCase().replaceFirst('www.', '');

  @override
  bool canHandle(String input) {
    final uri = _parse(input);
    return uri != null && _hosts.contains(_host(uri));
  }

  /// Classifies by path segments: a substring test treated a track named
  /// `likes-you` as a likes page and profiles as tracks.
  static _LinkKind _kindOf(String url) {
    final segments = Uri.parse(
      url,
    ).pathSegments.where((s) => s.isNotEmpty).toList();
    // `discover/sets/…` are generated system playlists, not user sets.
    if (segments.isEmpty || _reservedPaths.contains(segments[0])) {
      return _LinkKind.unsupported;
    }
    if (segments.length >= 3 && segments[1] == 'sets') {
      return _LinkKind.playlist;
    }
    if (segments.length == 2 && segments[1] == 'likes') return _LinkKind.likes;
    if (segments.length == 1 ||
        (segments.length == 2 &&
            (segments[1] == 'tracks' || segments[1] == 'popular-tracks'))) {
      return _LinkKind.artist;
    }
    if (segments.length >= 2 &&
        !_reservedPaths.contains(segments[0]) &&
        !_reservedPaths.contains(segments[1])) {
      return _LinkKind.track;
    }
    return _LinkKind.unsupported;
  }

  static String _resolveUrl(String url, String clientId) => Uri.https(
    'api-v2.soundcloud.com',
    '/resolve',
    {'url': url, 'client_id': clientId},
  ).toString();

  /// A rotated client id makes every call fail with 401/403 until it is
  /// scraped again; retry the whole operation once with a fresh one.
  Future<T> _withFreshClientIdOnAuthError<T>(
    Future<T> Function() operation,
  ) async {
    try {
      return await operation();
    } on DioException catch (error) {
      final status = error.response?.statusCode;
      if (status != 401 && status != 403) rethrow;
      await getClientId(forceRefresh: true);
      return operation();
    }
  }

  Future<Map<String, dynamic>> _fetchTrackByIdRaw(
    String trackId,
    String clientId,
  ) async {
    final response = await _get(
      "https://api-v2.soundcloud.com/tracks/$trackId?client_id=$clientId",
    );
    if (response.statusCode != 200) {
      throw RemoteServiceFailure(
        'SoundCloud track data',
        statusCode: response.statusCode,
      );
    }
    final rawData = response.data;
    if (rawData is! Map) {
      throw const UnsupportedMediaFailure('SoundCloud track metadata missing');
    }
    return Map<String, dynamic>.from(rawData);
  }

  Future<Map<String, dynamic>> _getTrackData(
    String trackId,
    String clientId,
  ) async {
    final trackData = await _fetchTrackByIdRaw(trackId, clientId);
    _requireStream(trackData);
    return trackData;
  }

  static bool _isTruncatedGoPlusSnippet(Map<String, dynamic> trackData) {
    final duration = trackData['duration'];
    final fullDuration = trackData['full_duration'];
    if (duration is int &&
        fullDuration is int &&
        fullDuration > 0 &&
        duration < fullDuration &&
        duration <= 35000) {
      return true;
    }
    final isSubHighTier =
        trackData['monetization_model']?.toString().toUpperCase() ==
        'SUB_HIGH_TIER';
    final access = trackData['access']?.toString().toLowerCase();
    if (isSubHighTier && access != 'playable') return true;
    return false;
  }

  /// Picks a downloadable full-length transcoding. Go+ previews (`snipped`,
  /// `/preview/` URLs, policy `SNIP`, `SUB_HIGH_TIER`, or 30s truncated
  /// `duration < full_duration`) are clips and DRM-encrypted HLS cannot be
  /// decoded, so neither counts.
  static _SoundCloudStream? _selectStream(Map<String, dynamic> trackData) {
    final policy = trackData['policy']?.toString().toUpperCase();
    if (policy == 'SNIP' || policy == 'BLOCK') return null;
    if (trackData['streamable'] == false) return null;
    final access = trackData['access']?.toString().toLowerCase();
    if (access == 'preview' || access == 'blocked') return null;
    if (_isTruncatedGoPlusSnippet(trackData)) return null;

    final media = trackData['media'];
    if (media is! Map) return null;
    final transcodings = media['transcodings'];
    if (transcodings is! List || transcodings.isEmpty) return null;

    int rank(Map<dynamic, dynamic> t) {
      final format = t['format'];
      if (format is! Map) return 99;
      final protocol = '${format['protocol'] ?? ''}'.toLowerCase();
      final mime = '${format['mime_type'] ?? ''}'.toLowerCase();
      return switch (protocol) {
        'progressive' when mime.contains('mpeg') => 0,
        'progressive' => 1,
        'hls' when mime.contains('mp4') => 2,
        'hls' when mime.contains('mpeg') => 3,
        'hls' => 4,
        _ => 99,
      };
    }

    bool isSnippedOrPreview(Map<dynamic, dynamic> t) {
      if (t['snipped'] == true) return true;
      final url = t['url'];
      if (url is! String || url.trim().isEmpty) return true;
      final lowerPath =
          Uri.tryParse(url)?.path.toLowerCase() ?? url.toLowerCase();
      if (lowerPath.contains('/preview/')) return true;
      final preset = t['preset']?.toString().toLowerCase();
      if (preset != null && preset.contains('preview')) return true;
      return false;
    }

    Map<dynamic, dynamic>? best;
    for (final t in transcodings) {
      if (t is! Map || isSnippedOrPreview(t)) continue;
      if (t['url'] is! String || t['format'] is! Map) continue;
      final candidateRank = rank(t);
      if (candidateRank == 99) continue;
      if (best == null || candidateRank < rank(best)) best = t;
    }
    if (best == null) return null;
    final format = best['format'] as Map;
    return _SoundCloudStream(
      url: best['url'] as String,
      isHls: '${format['protocol'] ?? ''}'.toLowerCase() == 'hls',
      mimeType: '${format['mime_type'] ?? ''}',
    );
  }

  static _SoundCloudStream _requireStream(Map<String, dynamic> trackData) {
    final stream = _selectStream(trackData);
    if (stream != null) return stream;
    final policy = trackData['policy']?.toString().toUpperCase();
    final access = trackData['access']?.toString().toLowerCase();
    if (policy == 'SNIP' ||
        access == 'preview' ||
        _isTruncatedGoPlusSnippet(trackData)) {
      throw const UnsupportedMediaFailure('SoundCloud Go+ preview only');
    }
    if (policy == 'BLOCK' || access == 'blocked') {
      throw const UnsupportedMediaFailure('SoundCloud track blocked');
    }
    throw const UnsupportedMediaFailure('SoundCloud stream');
  }

  /// Acquires either a progressive MP3 stream or a full-length unencrypted HLS
  /// VOD (AAC/MP3) playlist so SoundCloud tracks play immediately without
  /// downloading. Falls back to YouTube streaming when a SoundCloud track is
  /// GO+ preview-only, encrypted HLS, or Opus-only HLS.
  @override
  Future<ProviderStreamHandle?> acquire(String providerTrackId) async {
    try {
      return await _withFreshClientIdOnAuthError(() async {
        final clientId = await getClientId();
        var data =
            _peekWarmTrackPayload(providerTrackId) ??
            await _getTrackData(providerTrackId, clientId);
        var stream = _selectStream(data);
        if (stream == null) {
          return _acquireYoutubeFallbackForPayload(data);
        }

        String resolvedStreamUrl;
        try {
          resolvedStreamUrl = await getStreamUrl(
            stream.url,
            clientId,
            trackAuthorization: data['track_authorization'] as String?,
          );
        } on DioException catch (e) {
          final status = e.response?.statusCode;
          if ((status == 401 || status == 403 || status == 404) &&
              _warmTrackPayloads.remove(providerTrackId) != null) {
            data = await _getTrackData(providerTrackId, clientId);
            stream = _selectStream(data);
            if (stream == null) {
              return _acquireYoutubeFallbackForPayload(data);
            }
            resolvedStreamUrl = await getStreamUrl(
              stream.url,
              clientId,
              trackAuthorization: data['track_authorization'] as String?,
            );
          } else {
            rethrow;
          }
        }
        final url = Uri.parse(resolvedStreamUrl);

        if (stream.isHls) {
          final lowerMime = stream.mimeType.toLowerCase();
          // Skip Opus-only HLS on native Apple/Android players; AAC (`mp4`) and
          // MP3 (`mpeg` / `mpegurl`) play natively everywhere.
          if (lowerMime.contains('opus') || lowerMime.contains('ogg')) {
            return _acquireYoutubeFallbackForPayload(data);
          }
          final playlistResp = await _get(
            resolvedStreamUrl,
            options: Options(responseType: ResponseType.plain),
          );
          final rawPlaylist = playlistResp.data;
          if (rawPlaylist is! String || !rawPlaylist.contains('#EXTM3U')) {
            return _acquireYoutubeFallbackForPayload(data);
          }
          final rewritten = _absolutizeUnencryptedM3u8(rawPlaylist, url);
          if (rewritten == null) {
            return _acquireYoutubeFallbackForPayload(data);
          }
          return ProviderStreamHandle.hls(url: url, hlsPlaylistBody: rewritten);
        }

        final client = HttpClient();
        try {
          final request = await client.getUrl(url);
          request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
          final response = await request.close().timeout(
            const Duration(seconds: 20),
          );
          final range = response.headers.value(HttpHeaders.contentRangeHeader);
          final total = range == null
              ? null
              : int.tryParse(range.split('/').last);
          if (response.statusCode != HttpStatus.partialContent ||
              total == null ||
              total <= 0) {
            return await _acquireYoutubeFallbackForPayload(data);
          }
          await response.drain<void>();
          return ProviderStreamHandle(
            url: url,
            totalBytes: total,
            mimeType: 'audio/mpeg',
          );
        } finally {
          client.close(force: true);
        }
      });
    } on Object {
      return null;
    }
  }

  Future<ProviderStreamHandle?> _acquireYoutubeFallbackForPayload(
    Map<String, dynamic> data,
  ) async {
    final youtube = _youtube;
    if (youtube == null) return null;
    final preview = _previewMetadata(data);
    if (preview == null) return null;
    final fallback = await resolveFallbackMedia(preview);
    if (fallback == null || fallback.id.isEmpty) return null;
    return youtube.acquire(fallback.id);
  }

  /// Verifies an HLS VOD playlist is unencrypted and resolves any relative
  /// `#EXT-X-MAP` or segment URIs against [baseUrl] so it can be served from a
  /// local loopback `.m3u8` endpoint.
  static String? _absolutizeUnencryptedM3u8(String raw, Uri baseUrl) {
    var hasSegments = false;
    final out = StringBuffer();
    for (final rawLine in raw.split('\n')) {
      final line = rawLine.trimRight();
      final trimmed = line.trim();
      if (trimmed.isEmpty) {
        out.writeln();
        continue;
      }
      if (trimmed.startsWith('#EXT-X-KEY') &&
          !trimmed.contains('METHOD=NONE')) {
        return null;
      }
      if (trimmed.startsWith('#EXTINF')) {
        hasSegments = true;
        out.writeln(line);
        continue;
      }
      if (trimmed.startsWith('#EXT-X-MAP:')) {
        out.writeln(
          line.replaceAllMapped(
            RegExp(r'URI="([^"]+)"'),
            (m) => 'URI="${baseUrl.resolve(m.group(1)!).toString()}"',
          ),
        );
        continue;
      }
      if (trimmed.startsWith('#')) {
        out.writeln(line);
        continue;
      }
      out.writeln(baseUrl.resolve(trimmed).toString());
    }
    return hasSegments ? out.toString() : null;
  }

  /// Максимум идентификаторов на один запрос `/tracks?ids=`.
  static const _trackBatchSize = 50;

  /// `/resolve` отдаёт первые несколько треков плейлиста целиком, а остальные —
  /// заглушками `{id: N}`. Догружаем недостающие пачками вместо запроса на
  /// каждый трек: 200 треков — это 4 запроса вместо 200.
  Future<List<Map<String, dynamic>>> _hydratePlaylistTracks(
    List<dynamic> rawTracks,
    String clientId,
  ) async {
    final missingIds = <String>[];
    for (final raw in rawTracks) {
      if (raw is! Map) continue;
      if (raw['media'] == null) missingIds.add(raw['id'].toString());
    }

    final fetched = <String, Map<String, dynamic>>{};
    for (var start = 0; start < missingIds.length; start += _trackBatchSize) {
      final batch = missingIds.skip(start).take(_trackBatchSize).join(',');
      try {
        final res = await _get(
          'https://api-v2.soundcloud.com/tracks?ids=$batch&client_id=$clientId',
        );
        if (res.statusCode != 200) continue;
        for (final item in res.data as List) {
          if (item is Map) {
            fetched[item['id'].toString()] = item.cast<String, dynamic>();
          }
        }
      } on DioException catch (e) {
        // Протухший client_id валит все пачки: пусть resolve повторит
        // операцию со свежим, а не пометит треки недоступными.
        final status = e.response?.statusCode;
        if (status == 401 || status == 403) rethrow;
        await AppLogger.log(
          '[SoundCloudTrackSource._hydratePlaylistTracks] batch failed: $e',
        );
      } catch (e, st) {
        // Пачка могла упасть целиком — остальные всё равно грузим.
        await AppLogger.log(
          '[SoundCloudTrackSource._hydratePlaylistTracks] batch failed: '
          '$e, \nst: $st',
        );
      }
    }

    // Порядок плейлиста важнее порядка ответа: ответ по ids его не сохраняет.
    final result = <Map<String, dynamic>>[];
    for (final raw in rawTracks) {
      if (raw is! Map) continue;
      if (raw['media'] != null) {
        result.add(raw.cast<String, dynamic>());
        continue;
      }
      final hydrated = fetched[raw['id'].toString()];
      // Приватные, удалённые и недоступные в регионе треки в ответ не приходят.
      if (hydrated != null) result.add(hydrated);
    }
    return result;
  }

  static String? _upgradeArtworkUrl(String? rawUrl) {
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

  static String? _artwork(Map<String, dynamic> data) => _upgradeArtworkUrl(
    data['artwork_url'] as String? ??
        data['calculated_artwork_url'] as String? ??
        data['avatar_url'] as String?,
  );

  static int? _year(Map<String, dynamic> trackData) {
    for (final key in ['release_date', 'display_date', 'created_at']) {
      final value = trackData[key];
      if (value is! String || value.isEmpty) continue;
      final year = int.tryParse(value.split('-').first);
      if (year != null) return year;
    }
    return null;
  }

  /// Builds display metadata without requiring a direct SoundCloud stream.
  /// Prefers `full_duration` (Go+ tracks report 30_000 in `duration`) and
  /// `publisher_metadata.artist` when present.
  TrackPreview? _previewMetadata(Map<String, dynamic> trackData) {
    try {
      final permalinkUrl = trackData['permalink_url'] as String?;
      final title = trackData['title'] as String?;
      final id = trackData['id'];
      if (permalinkUrl == null || title == null || id == null) return null;

      final publisher = trackData['publisher_metadata'];
      final publisherArtist = publisher is Map
          ? publisher['artist']?.toString().trim()
          : null;
      final publisherAlbum = publisher is Map
          ? publisher['album_title']?.toString().trim()
          : null;
      final username = trackData['user']?['username'] as String?;
      final artist = (publisherArtist != null && publisherArtist.isNotEmpty)
          ? publisherArtist
          : (username != null && username.trim().isNotEmpty
                ? username.trim()
                : 'Unknown Artist');
      final fullDuration = trackData['full_duration'];
      final duration = trackData['duration'];
      final durationMs = (fullDuration is int && fullDuration > 0)
          ? fullDuration
          : (duration is int && duration > 0 ? duration : null);
      final album = (publisherAlbum != null && publisherAlbum.isNotEmpty)
          ? publisherAlbum
          : trackData['album'] as String?;
      return TrackPreview(
        urlFile: '',
        artworkUrl: _artwork(trackData),
        id: id.toString(),
        title: title,
        source: SourceType.soundcloud,
        originalUrl: permalinkUrl,
        album: album,
        duration: durationMs != null
            ? Duration(milliseconds: durationMs)
            : null,
        artist: artist,
        artistId: trackData['user']?['id'] == null
            ? null
            : 'soundcloud:artist:${trackData['user']['id']}',
        year: _year(trackData),
      );
    } catch (e, st) {
      AppLogger.log(
        '[SoundCloudTrackSource._previewMetadata] '
        'skipped track ${trackData['id']}: $e, \nst: $st',
      );
      return null;
    }
  }

  /// Стрим-ссылка здесь намеренно не резолвится: она живёт минуты, а
  /// [downloadSoundCloudTrack] всё равно получает свежую по `originalUrl`.
  /// Один лишний запрос на трек в экране подтверждения того не стоит.
  TrackPreview? _previewFromTrackData(Map<String, dynamic> trackData) {
    if (_selectStream(trackData) == null) return null;
    return _previewMetadata(trackData);
  }

  Future<void> _paceFallbackSearch() async {
    final now = DateTime.now();
    final at = _nextFallbackSearchAt.isAfter(now) ? _nextFallbackSearchAt : now;
    _nextFallbackSearchAt = at.add(_fallbackSearchSpacing);
    final wait = at.difference(now);
    if (wait > Duration.zero) await Future<void>.delayed(wait);
  }

  static ({String artist, String title})? _splitEmbeddedArtistTitle(
    String rawTitle,
  ) {
    final match = RegExp(r'^(.+?)\s+[-–—]\s+(.+)$').firstMatch(rawTitle.trim());
    if (match == null) return null;
    final artist = match.group(1)!.trim();
    final title = match.group(2)!.trim();
    if (artist.isEmpty || title.isEmpty) return null;
    return (artist: artist, title: title);
  }

  Future<Video?> _matchYoutubeVideo({
    required String id,
    required String title,
    required List<String> artists,
    required String url,
    required Duration duration,
    Set<String> excludedYoutubeIds = const {},
    void Function()? onYoutubeBotCheck,
  }) async {
    final youtube = _youtube;
    if (youtube == null) return null;
    final cleanArtists = artists
        .map((a) => a.trim())
        .where((a) => a.isNotEmpty && a.toLowerCase() != 'unknown artist')
        .toList();

    final embedded = _splitEmbeddedArtistTitle(title);
    var effectiveTitle = title.trim();
    if (embedded != null &&
        cleanArtists.isNotEmpty &&
        embedded.artist.toLowerCase() == cleanArtists.first.toLowerCase()) {
      effectiveTitle = embedded.title;
    }

    final targets = <SpotifyTrackMetadata>[
      SpotifyTrackMetadata(
        id: id,
        title: effectiveTitle,
        artists: cleanArtists,
        url: url,
        duration: duration,
      ),
      if (embedded != null &&
          (cleanArtists.isEmpty ||
              embedded.artist.toLowerCase() !=
                  cleanArtists.first.toLowerCase()))
        SpotifyTrackMetadata(
          id: id,
          title: embedded.title,
          artists: [embedded.artist],
          url: url,
          duration: duration,
        ),
    ];

    final queries = <String>[];
    void addQuery(String raw) {
      final clean = raw.trim().replaceAll(RegExp(r'\s+'), ' ');
      if (clean.isNotEmpty && !queries.contains(clean)) queries.add(clean);
    }

    if (embedded != null &&
        (cleanArtists.isEmpty ||
            embedded.artist.toLowerCase() !=
                cleanArtists.first.toLowerCase())) {
      addQuery('${embedded.artist} ${embedded.title} audio');
      addQuery('${embedded.artist} ${embedded.title}');
    }
    final prefix = cleanArtists.isEmpty
        ? effectiveTitle
        : '${cleanArtists.join(' ')} $effectiveTitle';
    addQuery('$prefix audio');
    addQuery(prefix);

    for (final query in queries) {
      try {
        await _paceFallbackSearch();
        final candidates = await youtube.search(query, limit: 10);
        for (final meta in targets) {
          final match = _matcher.best(
            meta,
            candidates,
            excludedIds: excludedYoutubeIds,
          );
          if (match != null) return match;
        }
      } catch (error, stackTrace) {
        if (error is YouTubeFailure && error.botCheck) {
          onYoutubeBotCheck?.call();
          await AppLogger.warning(
            'YouTube fallback search blocked by bot check.',
            operation: 'soundcloud.youtube_fallback',
            error: error,
            stackTrace: stackTrace,
          );
          return null;
        }
        await AppLogger.warning(
          'YouTube fallback search for SoundCloud track failed.',
          operation: 'soundcloud.youtube_fallback',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
    return null;
  }

  Future<TrackPreview?> _resolvePreviewWithFallback(
    Map<String, dynamic> trackData, {
    bool skipYoutube = false,
    void Function()? onYoutubeBotCheck,
  }) async {
    final direct = _previewFromTrackData(trackData);
    if (direct != null) return direct;
    if (_youtube == null || skipYoutube) return null;
    final base = _previewMetadata(trackData);
    if (base == null) return null;
    final video = await _matchYoutubeVideo(
      id: base.id,
      title: base.title,
      artists: [base.artist],
      url: base.originalUrl,
      duration: base.duration ?? Duration.zero,
      onYoutubeBotCheck: onYoutubeBotCheck,
    );
    if (video == null) return null;
    return base.copyWith(
      media: MediaLocator(
        type: SourceType.youtube,
        id: video.id.value,
        url: video.url,
      ),
      artworkUrl: base.artworkUrl ?? video.thumbnails.highResUrl,
      duration: base.duration ?? video.duration,
    );
  }

  Future<void> _collectPreviewsWithFallback(
    List<Map<String, dynamic>> rawTracks, {
    required List<TrackPreview> previews,
    required List<TrackResolutionIssue> issues,
  }) async {
    final pendingFallback = <({int slot, Map<String, dynamic> data})>[];
    final ordered = List<TrackPreview?>.filled(rawTracks.length, null);

    for (var i = 0; i < rawTracks.length; i++) {
      final trackData = rawTracks[i];
      final direct = _previewFromTrackData(trackData);
      if (direct != null) {
        ordered[i] = direct;
      } else if (_youtube != null) {
        pendingFallback.add((slot: i, data: trackData));
      } else {
        issues.add(_issueFor(trackData));
      }
    }

    // For bulk collections (artist profiles, large playlists, likes) with many
    // Go+/preview-only tracks, running paced YouTube searches eagerly during
    // Preview can stall "Looking up link..." for minutes. Return the base
    // metadata immediately and let `acquire()` resolve the YouTube fallback
    // lazily during download with live progress.
    if (pendingFallback.length > 6) {
      for (final item in pendingFallback) {
        final base = _previewMetadata(item.data);
        if (base != null) {
          ordered[item.slot] = base;
        } else {
          issues.add(_issueFor(item.data));
        }
      }
    } else {
      var youtubeBotChecked = false;
      for (var start = 0; start < pendingFallback.length; start += 3) {
        final batch = pendingFallback.skip(start).take(3).toList();
        final resolved = await Future.wait(
          batch.map(
            (item) => _resolvePreviewWithFallback(
              item.data,
              skipYoutube: youtubeBotChecked,
              onYoutubeBotCheck: () => youtubeBotChecked = true,
            ),
          ),
        );
        for (var i = 0; i < batch.length; i++) {
          final preview = resolved[i];
          if (preview != null) {
            ordered[batch[i].slot] = preview;
          } else {
            issues.add(_issueFor(batch[i].data));
          }
        }
      }
    }

    for (final preview in ordered) {
      if (preview != null) previews.add(preview);
    }
  }

  /// Tracks that cannot be imported are reported, not silently dropped.
  static TrackResolutionIssue _issueFor(Map<dynamic, dynamic> trackData) =>
      TrackResolutionIssue(
        label:
            trackData['title'] as String? ?? 'SoundCloud #${trackData['id']}',
        reason: TrackResolutionIssueReason.unavailable,
      );

  Future<ResolvedTrackInput> _parseTrackPreviewFromPlaylist(
    String playlistUrl,
  ) async {
    try {
      final previews = <TrackPreview>[];
      final issues = <TrackResolutionIssue>[];
      final clientId = await getClientId();
      final expandedUrl = await resolveShortSoundCloudUrl(playlistUrl);
      final res = await _get(_resolveUrl(expandedUrl, clientId));
      if (res.statusCode != 200) {
        throw const RemoteServiceFailure('SoundCloud resolve');
      }
      final jsonPlaylistData = res.data;
      final listTrackData = jsonPlaylistData['tracks'] as List;
      final hydrated = await _hydratePlaylistTracks(listTrackData, clientId);
      final hydratedIds = {for (final t in hydrated) t['id'].toString()};
      for (final raw in listTrackData) {
        if (raw is Map && !hydratedIds.contains(raw['id'].toString())) {
          issues.add(_issueFor(raw));
        }
      }
      await _collectPreviewsWithFallback(
        hydrated,
        previews: previews,
        issues: issues,
      );

      if (previews.isEmpty) {
        throw const EmptyResultFailure('resolve SoundCloud playlist');
      }
      return ResolvedTrackInput(
        input: playlistUrl,
        sourceType: SourceType.soundcloud,
        tracks: previews,
        issues: issues,
        collection: ResolvedTrackCollection(
          id: 'soundcloud:playlist:${jsonPlaylistData['id']}',
          name: jsonPlaylistData['title'] as String? ?? 'New Playlist',
          description: jsonPlaylistData['description'] as String?,
          imageUrl: _artwork(jsonPlaylistData as Map<String, dynamic>),
        ),
      );
    } catch (e, st) {
      await AppLogger.log(
        '[SoundCloudTrackSource._parseTrackPreviewFromPlaylist] ERROR: URL: $playlistUrl, Error: $e, StackTrace: \n$st',
      );
      rethrow;
    }
  }

  /// Лайки отдаются страницами по [_likesPageSize]; идём по `next_href`, пока
  /// он есть, поэтому потолка на количество лайков нет. Единственная защита —
  /// от зацикливания, если API вернёт уже пройденную ссылку.
  static const _likesPageSize = 200;

  Future<List<Map<String, dynamic>>> _fetchAllLikes(
    String userId,
    String clientId,
  ) async {
    final items = <Map<String, dynamic>>[];
    final visited = <String>{};
    String? url =
        'https://api-v2.soundcloud.com/users/$userId/likes'
        '?client_id=$clientId&limit=$_likesPageSize';

    while (url != null && visited.add(url)) {
      final res = await _get(url);
      if (res.statusCode != 200) {
        // Первая страница обязательна, оборванный хвост — уже не повод падать.
        if (items.isEmpty) throw const RemoteServiceFailure('SoundCloud likes');
        break;
      }
      for (final item in res.data['collection'] as List<dynamic>) {
        if (item is Map) items.add(item.cast<String, dynamic>());
      }

      final next = res.data['next_href'] as String?;
      url = next == null
          ? null
          : next.contains('client_id=')
          ? next
          : '$next&client_id=$clientId';
    }
    return items;
  }

  Future<ResolvedTrackInput> _parseTracksFromLikes(String likesUrl) async {
    try {
      final clientId = await getClientId();
      final user = Uri.parse(likesUrl).pathSegments.first;
      final userJson = await _resolveUserJson(
        'https://soundcloud.com/$user',
        clientId,
      );
      final userId = userJson['id'].toString();

      final previews = <TrackPreview>[];
      final issues = <TrackResolutionIssue>[];
      final rawLikes = <Map<String, dynamic>>[
        for (final item in await _fetchAllLikes(userId, clientId))
          if (item['track'] is Map)
            (item['track'] as Map).cast<String, dynamic>(),
      ];
      final hydrated = await _hydratePlaylistTracks(rawLikes, clientId);
      final hydratedIds = {for (final t in hydrated) t['id'].toString()};
      for (final raw in rawLikes) {
        if (!hydratedIds.contains(raw['id'].toString())) {
          issues.add(_issueFor(raw));
        }
      }
      await _collectPreviewsWithFallback(
        hydrated,
        previews: previews,
        issues: issues,
      );

      if (previews.isEmpty) {
        throw const EmptyResultFailure('resolve SoundCloud likes');
      }

      return ResolvedTrackInput(
        input: likesUrl,
        sourceType: SourceType.soundcloud,
        tracks: previews,
        issues: issues,
        collection: ResolvedTrackCollection(
          id: 'soundcloud:likes:$userId',
          name:
              'soundcloud - ${userJson['permalink'] ?? userJson['username'] ?? ''}',
          description: userJson['description'] as String?,
          imageUrl: _upgradeArtworkUrl(userJson['avatar_url'] as String?),
        ),
      );
    } catch (e, st) {
      await AppLogger.log(
        '[SoundCloudTrackSource._parseTracksFromLikes] ERROR: URL: $likesUrl, Error: $e, StackTrace: \n$st',
      );
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _resolveUserJson(
    String profileUrl,
    String clientId,
  ) async {
    final res = await _get(_resolveUrl(profileUrl, clientId));
    if (res.statusCode != 200) {
      throw const RemoteServiceFailure('SoundCloud user resolve');
    }
    final data = res.data;
    if (data is! Map) throw const ParseFailure();
    return Map<String, dynamic>.from(data);
  }

  Future<TrackPreview> fetchPreview(String input) async {
    try {
      final clientId = await getClientId();
      final expandedUrl = await resolveShortSoundCloudUrl(input);
      final jsonTrackData = await fetchTrackJson(expandedUrl, clientId);
      final kind = jsonTrackData['kind'];
      if (kind != null && kind != 'track') {
        throw UnsupportedSourceFailure(input);
      }
      final id = jsonTrackData['id'];
      if (id == null) throw const ParseFailure();
      final trackData = await _fetchTrackByIdRaw(id.toString(), clientId);
      final preview = await _resolvePreviewWithFallback(trackData);
      if (preview != null) return preview;
      _requireStream(trackData);
      throw const ParseFailure();
    } catch (e, st) {
      await AppLogger.log(
        '[SoundCloudTrackSource.fetchPreview] Error fetching preview from URL: $input, Error: $e, StackTrace: \n$st',
      );
      rethrow;
    }
  }

  static const _artistTracksCap = 500;

  Future<List<Map<String, dynamic>>> _fetchArtistTracks(
    String userId,
    String clientId, {
    bool popularOnly = false,
  }) async {
    final endpoint = popularOnly ? 'toptracks' : 'tracks';
    final items = <Map<String, dynamic>>[];
    final visited = <String>{};
    String? url =
        'https://api-v2.soundcloud.com/users/$userId/$endpoint'
        '?client_id=$clientId&limit=$_likesPageSize&linked_partitioning=1';

    while (url != null &&
        visited.add(url) &&
        items.length < _artistTracksCap) {
      final res = await _get(url);
      if (res.statusCode != 200) {
        if (items.isEmpty) {
          throw const RemoteServiceFailure('SoundCloud artist tracks');
        }
        break;
      }
      final collection = res.data is Map ? res.data['collection'] : null;
      if (collection is! List) break;
      for (final item in collection) {
        if (item is Map) {
          items.add(item.cast<String, dynamic>());
          if (items.length >= _artistTracksCap) break;
        }
      }

      final next = res.data['next_href'] as String?;
      url = next == null
          ? null
          : next.contains('client_id=')
          ? next
          : '$next&client_id=$clientId';
    }
    return items;
  }

  Future<ResolvedTrackInput> _parseTracksFromArtist(String artistUrl) async {
    try {
      final clientId = await getClientId();
      final segments = Uri.parse(
        artistUrl,
      ).pathSegments.where((s) => s.isNotEmpty).toList();
      final user = segments.first;
      final popularOnly = segments.length >= 2 && segments[1] == 'popular-tracks';
      final userJson = await _resolveUserJson(
        'https://soundcloud.com/$user',
        clientId,
      );
      final userId = userJson['id'].toString();

      final rawTracks = await _fetchArtistTracks(
        userId,
        clientId,
        popularOnly: popularOnly,
      );
      final previews = <TrackPreview>[];
      final issues = <TrackResolutionIssue>[];
      final hydrated = await _hydratePlaylistTracks(rawTracks, clientId);
      final hydratedIds = {for (final t in hydrated) t['id'].toString()};
      for (final raw in rawTracks) {
        if (!hydratedIds.contains(raw['id'].toString())) {
          issues.add(_issueFor(raw));
        }
      }
      await _collectPreviewsWithFallback(
        hydrated,
        previews: previews,
        issues: issues,
      );

      if (previews.isEmpty) {
        throw const EmptyResultFailure('resolve SoundCloud artist tracks');
      }

      final displayName =
          (userJson['username'] as String?)?.trim().isNotEmpty == true
          ? (userJson['username'] as String).trim()
          : (userJson['permalink'] as String?) ?? user;

      return ResolvedTrackInput(
        input: artistUrl,
        sourceType: SourceType.soundcloud,
        tracks: previews,
        issues: issues,
        collection: ResolvedTrackCollection(
          id: 'soundcloud:artist:$userId',
          name: displayName,
          description: userJson['description'] as String?,
          imageUrl: _upgradeArtworkUrl(userJson['avatar_url'] as String?),
        ),
      );
    } catch (e, st) {
      await AppLogger.log(
        '[SoundCloudTrackSource._parseTracksFromArtist] ERROR: URL: $artistUrl, Error: $e, StackTrace: \n$st',
      );
      rethrow;
    }
  }

  @override
  Future<ResolvedTrackInput> resolve(String input) async {
    try {
      return await _withFreshClientIdOnAuthError(() async {
        final url = await resolveShortSoundCloudUrl(input);

        return switch (_kindOf(url)) {
          _LinkKind.playlist => await _parseTrackPreviewFromPlaylist(url),
          _LinkKind.likes => await _parseTracksFromLikes(url),
          _LinkKind.artist => await _parseTracksFromArtist(url),
          _LinkKind.track => ResolvedTrackInput.single(await fetchPreview(url)),
          _LinkKind.unsupported => throw UnsupportedSourceFailure(input),
        };
      });
    } catch (e, st) {
      await AppLogger.log(
        '[SoundCloudTrackSource.resolve] Error resolving URL: $input, Error: $e, StackTrace: \n$st',
      );
      rethrow;
    }
  }

  Future<String>? _inFlightClientId;
  static final _scriptUrlRegex = RegExp(
    r'<script[^>]+src="(https://a-v2\.sndcdn\.com/assets/[^"]+\.js)"',
  );
  static final _clientIdRegex = RegExp(r'client_id:"([a-zA-Z0-9]+)"');

  Future<String> getClientId({bool forceRefresh = false}) {
    if (forceRefresh) {
      _cachedClientId = null;
      _fallbackUntil = null;
    }
    if (_cachedClientId != null) return Future.value(_cachedClientId!);
    final fallbackUntil = _fallbackUntil;
    if (fallbackUntil != null && DateTime.now().isBefore(fallbackUntil)) {
      return Future.value(_fallbackClientId);
    }
    final existing = _inFlightClientId;
    if (existing != null && !forceRefresh) return existing;
    late final Future<String> future;
    future = _resolveClientId().whenComplete(() {
      if (identical(_inFlightClientId, future)) _inFlightClientId = null;
    });
    _inFlightClientId = future;
    return future;
  }

  static String? _extractClientIdFromJs(String jsSource) =>
      _clientIdRegex.firstMatch(jsSource)?.group(1);

  Future<String> _resolveClientId() async {
    try {
      final homeRes = await _get(
        'https://soundcloud.com',
        options: Options(responseType: ResponseType.plain),
      );
      final html = homeRes.data as String;
      final scriptUrls = await Isolate.run(
        () => _scriptUrlRegex
            .allMatches(html)
            .map((m) => m.group(1)!)
            .toList(growable: false),
      );

      for (final url in scriptUrls.reversed) {
        final jsRes = await _get(
          url,
          options: Options(responseType: ResponseType.plain),
        );
        final jsBody = jsRes.data as String;
        final found = await Isolate.run(() => _extractClientIdFromJs(jsBody));
        if (found != null) {
          _cachedClientId = found;
          _fallbackUntil = null;
          return found;
        }
      }
    } catch (error, stackTrace) {
      await AppLogger.warning(
        'Using the bundled SoundCloud client fallback.',
        operation: 'soundcloud.resolve_client_id',
        error: error,
        stackTrace: stackTrace,
      );
    }

    // Fallback to bundled value if parsing fails; try scraping again later.
    _fallbackUntil = DateTime.now().add(_fallbackTtl);
    return _fallbackClientId;
  }

  void invalidateClientId() {
    _cachedClientId = null;
    _fallbackUntil = null;
  }

  Future<Map<String, dynamic>> fetchTrackJson(
    String url,
    String clientId,
  ) async {
    try {
      final res = await _get(_resolveUrl(url, clientId));

      if (res.statusCode != 200) {
        throw RemoteServiceFailure(
          'SoundCloud resolve',
          statusCode: res.statusCode,
        );
      }
      final data = res.data;
      if (data is! Map) {
        throw const UnsupportedMediaFailure('SoundCloud track metadata');
      }
      return Map<String, dynamic>.from(data);
    } on DioException catch (e, st) {
      await AppLogger.log(
        '[SoundcloudTrackSource.fetchTrackJson] DioException for URL: $url, Error: ${e.message}, statusCode: ${e.response?.statusCode}, stackTrace: \n$st',
      );
      rethrow;
    } catch (e, st) {
      await AppLogger.log(
        '[SoundcloudTrackSource.fetchTrackJson] Error resolving URL: $url, Error: $e, stackTrace: \n$st',
      );
      rethrow;
    }
  }

  /// [trackAuthorization] comes from the track JSON; many tracks answer the
  /// stream request with 401/403 without it.
  Future<String> getStreamUrl(
    String transcodingUrl,
    String clientId, {
    String? trackAuthorization,
  }) async {
    final transcoding = Uri.parse(transcodingUrl);
    final url = transcoding
        .replace(
          queryParameters: {
            ...transcoding.queryParameters,
            'client_id': clientId,
            'track_authorization': ?trackAuthorization,
          },
        )
        .toString();

    try {
      final res = await _get(url);
      final data = res.data;
      final resolvedUrl = data is Map ? data['url'] : null;
      if (resolvedUrl is! String || resolvedUrl.trim().isEmpty) {
        throw const UnsupportedMediaFailure('SoundCloud stream URL missing');
      }
      return resolvedUrl;
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) {
        await AppLogger.log(
          '[SoundCloudTrackSource.getStreamUrl] 404 error - stream URL may have expired: $transcodingUrl',
        );
      } else {
        await AppLogger.log(
          '[SoundCloudTrackSource.getStreamUrl] Error fetching stream URL: ${e.response?.statusCode} - $e',
        );
      }
      rethrow;
    }
  }

  Future<String> downloadFile(
    String url,
    String filename, {
    OperationCancellation? cancellation,
  }) async {
    File? partialFile;
    try {
      cancellation?.throwIfCancelled();
      final dir = await getApplicationDocumentsDirectory();
      final file = File(p.join(dir.path, filename));
      if (await file.exists()) return filename;

      final downloadFile = File('${file.path}.part');
      partialFile = downloadFile;
      final cancelToken = CancelToken();
      cancellation?.whenCancelled.then((_) {
        if (!cancelToken.isCancelled) cancelToken.cancel();
      });

      await _retryPolicy.execute(() async {
        if (await downloadFile.exists()) await downloadFile.delete();
        await _dio.download(
          url,
          downloadFile.path,
          cancelToken: cancelToken,
          deleteOnError: true,
        );
      });
      cancellation?.throwIfCancelled();
      await downloadFile.rename(file.path);
      return filename;
    } catch (e, st) {
      if (partialFile != null && await partialFile.exists()) {
        await partialFile.delete();
      }
      await AppLogger.log(
        '[SoundCloudTrackSource.downloadFile] ERROR downloading from URL: $url, Filename: $filename, Error: $e, StackTrace: \n$st',
      );
      rethrow;
    }
  }

  /// Downloads an HLS stream segment by segment over Dio (retry, cancel),
  /// then remuxes locally: concatenated fMP4/Opus segments lack a proper
  /// header and duration, MP3 segments concatenate into a valid file.
  Future<String> _downloadHls(
    String playlistUrl,
    String filename,
    _SoundCloudStream stream, {
    OperationCancellation? cancellation,
  }) async {
    cancellation?.throwIfCancelled();
    final dir = await getApplicationDocumentsDirectory();
    final file = File(p.join(dir.path, filename));
    if (await file.exists()) return filename;

    final cancelToken = CancelToken();
    cancellation?.whenCancelled.then((_) {
      if (!cancelToken.isCancelled) cancelToken.cancel();
    });

    final playlist = await _get(
      playlistUrl,
      options: Options(responseType: ResponseType.plain),
      cancelToken: cancelToken,
    );
    final base = Uri.parse(playlistUrl);
    final parts = <Uri>[];
    for (final raw in (playlist.data as String).split('\n')) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#EXT-X-KEY') && !line.contains('METHOD=NONE')) {
        throw const UnsupportedMediaFailure('SoundCloud encrypted HLS');
      }
      if (line.startsWith('#EXT-X-MAP')) {
        final uri = RegExp(r'URI="([^"]+)"').firstMatch(line)?.group(1);
        if (uri != null) parts.add(base.resolve(uri));
        continue;
      }
      if (line.startsWith('#')) continue;
      parts.add(base.resolve(line));
    }
    if (parts.isEmpty) throw const ParseFailure();

    final partial = File('${file.path}.part');
    final remuxed = File('${file.path}.remux.${stream.extension}');
    try {
      final sink = partial.openWrite();
      try {
        for (final part in parts) {
          cancellation?.throwIfCancelled();
          final res = await _retryPolicy.execute(
            () => _dio.getUri<List<int>>(
              part,
              options: Options(responseType: ResponseType.bytes),
              cancelToken: cancelToken,
            ),
          );
          sink.add(res.data ?? const []);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      cancellation?.throwIfCancelled();

      if (stream.isMp3) {
        await partial.rename(file.path);
        return filename;
      }
      if (await remuxed.exists()) await remuxed.delete();
      final done = Completer<void>();
      final session = await FFmpegKit.executeWithArgumentsAsync(
        [
          '-y',
          '-i',
          partial.path,
          '-vn',
          if (stream.isAac) ...[
            '-c:a',
            'copy',
          ] else ...[
            '-c:a',
            'aac',
            '-b:a',
            '192k',
          ],
          '-f',
          'mp4',
          remuxed.path,
        ],
        (_) {
          if (!done.isCompleted) done.complete();
        },
      );
      unawaited(
        cancellation?.whenCancelled.then((_) {
          final sessionId = session.getSessionId();
          if (sessionId != null) {
            FFmpegKit.cancel(sessionId);
          } else {
            FFmpegKit.cancel();
          }
        }),
      );
      await done.future;
      cancellation?.throwIfCancelled();
      final code = await session.getReturnCode();
      if (!ReturnCode.isSuccess(code) || !await remuxed.exists()) {
        throw const UnsupportedMediaFailure('SoundCloud HLS remux');
      }
      await remuxed.rename(file.path);
      if (await partial.exists()) await partial.delete();
      return filename;
    } catch (e, st) {
      if (await partial.exists()) await partial.delete();
      if (await remuxed.exists()) await remuxed.delete();
      await AppLogger.log(
        '[SoundCloudTrackSource._downloadHls] ERROR: $playlistUrl, Filename: $filename, Error: $e, StackTrace: \n$st',
      );
      rethrow;
    }
  }

  /// Canonical `https://soundcloud.com/<path>` without query or fragment.
  /// Only short links (on.soundcloud.com, snd.sc) need network redirects.
  Future<String> resolveShortSoundCloudUrl(String shortUrl) async {
    try {
      var current = _parse(shortUrl);
      if (current == null) throw UnsupportedSourceFailure(shortUrl);
      final visited = <Uri>{};

      for (var redirectCount = 0; redirectCount < 8; redirectCount++) {
        if (!_shortHosts.contains(_host(current!))) {
          if (!_hosts.contains(_host(current))) {
            throw UnsupportedSourceFailure(shortUrl);
          }
          return Uri(
            scheme: 'https',
            host: 'soundcloud.com',
            path: current.path,
          ).toString();
        }
        if (!visited.add(current)) {
          throw const RemoteServiceFailure('SoundCloud redirect cycle');
        }

        final response = await _retryPolicy.execute(
          () => _redirectDio.getUri(current!),
        );
        final location = response.headers.value('location');
        if (location == null || location.isEmpty) {
          throw const ParseFailure();
        }
        current = current.resolve(location);
      }

      throw const RemoteServiceFailure('SoundCloud redirect limit');
    } catch (e, st) {
      await AppLogger.log(
        '[SoundCloudTrackSource.resolveShortSoundCloudUrl] ERROR resolving URL: $shortUrl, Error: $e, StackTrace: \n$st',
      );
      rethrow;
    }
  }

  /// Earlier versions always saved `.mp3`; HLS AAC/Opus is saved as `.m4a`.
  Future<String?> _existingDownload(String filename) async {
    final dir = await getApplicationDocumentsDirectory();
    for (final extension in ['mp3', 'm4a']) {
      final name = '$filename.$extension';
      if (await File(p.join(dir.path, name)).exists()) return name;
    }
    return null;
  }

  Future<String> downloadSoundCloudTrack(
    String trackUrl,
    String filename, {
    OperationCancellation? cancellation,
  }) async {
    try {
      final existing = await _existingDownload(filename);
      if (existing != null) return existing;

      return await _withFreshClientIdOnAuthError(() async {
        final clientId = await getClientId();
        final expandedUrl = await resolveShortSoundCloudUrl(trackUrl);
        final jsonTrackData = await fetchTrackJson(expandedUrl, clientId);
        final stream = _requireStream(jsonTrackData);
        final streamUrl = await getStreamUrl(
          stream.url,
          clientId,
          trackAuthorization: jsonTrackData['track_authorization'] as String?,
        );

        if (!stream.isHls) {
          return downloadFile(
            streamUrl,
            '$filename.mp3',
            cancellation: cancellation,
          );
        }
        return _downloadHls(
          streamUrl,
          '$filename.${stream.extension}',
          stream,
          cancellation: cancellation,
        );
      });
    } catch (e, st) {
      await AppLogger.log(
        '[SoundCloudTrackSource.downloadSoundCloudTrack] ERROR: URL: $trackUrl, Filename: $filename, Error: $e, StackTrace: \n$st',
      );
      rethrow;
    }
  }

  /// Resolves a YouTube [MediaLocator] for a SoundCloud preview (e.g. Go+ or
  /// HLS-only search result) when direct SoundCloud ranged streaming is not
  /// available.
  Future<MediaLocator?> resolveFallbackMedia(TrackPreview preview) async {
    if (preview.source != SourceType.soundcloud || _youtube == null) {
      return null;
    }
    final video = await _matchYoutubeVideo(
      id: preview.id,
      title: preview.title,
      artists: [preview.artist],
      url: preview.originalUrl,
      duration: preview.duration ?? Duration.zero,
    );
    if (video == null) return null;
    return MediaLocator(
      type: SourceType.youtube,
      id: video.id.value,
      url: video.url,
    );
  }

  @override
  Future<TrackPreview?> findAlternateYoutube(
    Track track, {
    required Set<String> excludedVideoIds,
  }) async {
    if (track.source.type != SourceType.soundcloud || _youtube == null) {
      return null;
    }
    final video = await _matchYoutubeVideo(
      id: track.id,
      title: track.title,
      artists: track.artists.map((a) => a.name).toList(),
      url: track.source.originalUrl,
      duration: track.duration,
      excludedYoutubeIds: excludedVideoIds,
    );
    if (video == null) return null;
    return TrackPreview(
      id: video.id.value,
      title: track.title,
      artist: track.artists.isEmpty
          ? 'Unknown Artist'
          : track.artists.map((a) => a.name).join(', '),
      artworkUrl: track.imageUrl ?? video.thumbnails.highResUrl,
      duration: video.duration ?? track.duration,
      source: SourceType.youtube,
      originalUrl: video.url,
      urlFile: '',
    );
  }

  @override
  Future<TrackPreview?> findFallback(Track track) async {
    if (track.source.type != SourceType.soundcloud || _youtube == null) {
      return null;
    }
    final video = await _matchYoutubeVideo(
      id: track.id,
      title: track.title,
      artists: track.artists.map((a) => a.name).toList(),
      url: track.source.originalUrl,
      duration: track.duration,
      excludedYoutubeIds: {
        if (track.source.media?.type == SourceType.youtube)
          track.source.media!.id,
      },
    );
    if (video == null) return null;
    return TrackPreview(
      id: video.id.value,
      title: track.title,
      artist: track.artists.isEmpty
          ? 'Unknown Artist'
          : track.artists.map((a) => a.name).join(', '),
      artworkUrl: track.imageUrl ?? video.thumbnails.highResUrl,
      duration: video.duration ?? track.duration,
      source: SourceType.youtube,
      originalUrl: video.url,
      urlFile: '',
    );
  }

  @override
  Future<String> download(
    TrackPreview track, {
    OperationCancellation? cancellation,
  }) async {
    if (track.media?.type == SourceType.youtube && _youtube != null) {
      return _youtube.download(
        TrackPreview(
          id: track.media!.id,
          title: track.title,
          artist: track.artist,
          source: SourceType.youtube,
          originalUrl: track.media!.url,
          urlFile: '',
        ),
        cancellation: cancellation,
      );
    }
    final filename = downloadFilename(track);
    return downloadSoundCloudTrack(
      track.originalUrl,
      filename,
      cancellation: cancellation,
    );
  }

  static String downloadFilename(TrackPreview track) => audioFileBase(
    artist: track.artist,
    title: track.title,
    source: 'soundcloud',
    id: track.id,
  );
}
