import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:owlsonic/layers/domain/entities/track_lyrics.dart';
import 'package:owlsonic/layers/domain/repositories/lyrics_provider.dart';
import 'package:owlsonic/layers/domain/services/lrc_parser.dart';
import 'package:owlsonic/layers/domain/services/lyrics_track_matcher.dart';

/// Fetches synced (`.lrc`) and plain lyrics from NetEase Cloud Music's public
/// lyric API. Covers global releases as well as CIS/hip-hop/electronic/indie
/// tracks often missing from LRCLIB.
class NeteaseLyricsProvider implements LyricsProvider {
  NeteaseLyricsProvider({
    Dio? dio,
    LyricsTrackMatcher matcher = const LyricsTrackMatcher(),
    LrcParser lrcParser = const LrcParser(),
    this.baseUrl = 'https://music.163.com',
    this.requestTimeout = const Duration(seconds: 10),
  }) : _dio =
           dio ??
           Dio(
             BaseOptions(
               connectTimeout: requestTimeout,
               receiveTimeout: requestTimeout,
               sendTimeout: requestTimeout,
             ),
           ),
       _matcher = matcher,
       _lrcParser = lrcParser;

  final Dio _dio;
  final LyricsTrackMatcher _matcher;
  final LrcParser _lrcParser;
  final String baseUrl;
  final Duration requestTimeout;

  static const _headers = {
    'Referer': 'https://music.163.com/',
    'User-Agent':
        'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36',
  };

  @override
  LyricsSource get source => LyricsSource.netease;

  @override
  Future<LyricsProviderResult> resolve(LyricsRequest request) async {
    final search = _matcher.buildSearchCandidate(request);
    if (search.title.isEmpty || search.artist.isEmpty) {
      return const LyricsProviderNotFound();
    }

    try {
      final base = baseUrl.replaceFirst(RegExp(r'/$'), '');
      final searchResp = await _dio.post<dynamic>(
        '$base/api/search/get/web',
        data: {
          's': '${search.artist} ${search.title}'.trim(),
          'type': 1,
          'offset': 0,
          'total': 'true',
          'limit': 10,
        },
        options: Options(
          headers: _headers,
          contentType: Headers.formUrlEncodedContentType,
          responseType: ResponseType.plain,
          validateStatus: (_) => true,
        ),
      );
      if (searchResp.statusCode != 200) {
        return _statusFailure(searchResp.statusCode);
      }

      final searchJson = _decodeMap(searchResp.data);
      final resultObj = searchJson['result'];
      if (resultObj is! Map) return const LyricsProviderNotFound();
      final rawSongs = resultObj['songs'];
      if (rawSongs is! List || rawSongs.isEmpty) {
        return const LyricsProviderNotFound();
      }

      final parsedSongs = <_NeteaseSong>[];
      for (final raw in rawSongs) {
        if (raw is! Map) continue;
        final id = raw['id']?.toString();
        final name = (raw['name'] as String?)?.trim();
        if (id == null || id.isEmpty || name == null || name.isEmpty) continue;
        final artistsList = raw['artists'];
        final artistNames = artistsList is List
            ? artistsList
                  .whereType<Map>()
                  .map((a) => (a['name'] as String?)?.trim() ?? '')
                  .where((s) => s.isNotEmpty)
                  .join(', ')
            : '';
        if (artistNames.isEmpty) continue;
        final albumMap = raw['album'];
        final albumName = albumMap is Map
            ? (albumMap['name'] as String?)?.trim()
            : null;
        final durationMs = (raw['duration'] as num?)?.toInt();
        parsedSongs.add(
          _NeteaseSong(
            id: id,
            title: name,
            artist: artistNames,
            album: albumName,
            duration: durationMs != null && durationMs > 0
                ? Duration(milliseconds: durationMs)
                : null,
          ),
        );
      }
      if (parsedSongs.isEmpty) return const LyricsProviderNotFound();

      // Deduplicate identical normalized `(title, artist)` hits within ±4.5s.
      final uniqueSongs = _dedupSongs(parsedSongs, request.duration);
      final match = _matcher.match(
        request,
        uniqueSongs.map((s) => s.candidate),
      );
      if (match.disposition != LyricsMatchDisposition.accepted ||
          match.candidate == null) {
        return match.disposition == LyricsMatchDisposition.ambiguous
            ? LyricsProviderAmbiguous(
                bestConfidence: match.confidence,
                matchedTitle: match.candidate?.title,
                matchedArtist: match.candidate?.artist,
                matchedDurationMs: match.candidate?.duration?.inMilliseconds,
              )
            : const LyricsProviderNotFound();
      }

      final chosen = uniqueSongs.firstWhere(
        (s) => s.id == match.candidate!.sourceId,
      );
      final lyricResp = await _dio.get<dynamic>(
        '$base/api/song/lyric',
        queryParameters: {'id': chosen.id, 'lv': 1, 'kv': 1, 'tv': -1},
        options: Options(
          headers: _headers,
          responseType: ResponseType.plain,
          validateStatus: (_) => true,
        ),
      );
      if (lyricResp.statusCode != 200) {
        return _statusFailure(lyricResp.statusCode);
      }

      final lyricJson = _decodeMap(lyricResp.data);
      if (lyricJson['nolyric'] == true || lyricJson['uncollected'] == true) {
        return const LyricsProviderNotFound();
      }
      final lrcMap = lyricJson['lrc'];
      final rawLyric = lrcMap is Map
          ? (lrcMap['lyric'] as String?)?.trim()
          : null;
      if (rawLyric == null || rawLyric.isEmpty) {
        return const LyricsProviderNotFound();
      }

      final cleanedLyric = _stripMetadataCredits(rawLyric);
      final parsedLrc = _lrcParser.parse(cleanedLyric);
      if (parsedLrc case LrcParseSuccess(:final plainText)) {
        if (plainText.trim().isEmpty) return const LyricsProviderNotFound();
        return LyricsProviderFound(
          plainText: plainText,
          syncedText: cleanedLyric,
          sourceId: chosen.id,
          matchConfidence: match.confidence,
          matchedTitle: chosen.title,
          matchedArtist: chosen.artist,
          matchedDurationMs: chosen.duration?.inMilliseconds,
        );
      }

      // Plain unsynced text stored in `lyric`.
      final plainCleaned = cleanedLyric
          .replaceAll(RegExp(r'\[[^\]]*\]'), '')
          .trim();
      if (plainCleaned.isEmpty) return const LyricsProviderNotFound();
      return LyricsProviderFound(
        plainText: plainCleaned,
        sourceId: chosen.id,
        matchConfidence: match.confidence,
        matchedTitle: chosen.title,
        matchedArtist: chosen.artist,
        matchedDurationMs: chosen.duration?.inMilliseconds,
      );
    } on DioException catch (e) {
      return LyricsProviderTemporaryFailure(
        code: 'netease_network',
        details: e.type.name,
      );
    } catch (_) {
      return const LyricsProviderNotFound();
    }
  }

  List<_NeteaseSong> _dedupSongs(
    List<_NeteaseSong> songs,
    Duration? targetDuration,
  ) {
    final groups = <String, List<_NeteaseSong>>{};
    for (final s in songs) {
      final key =
          '${_matcher.stripBenignTitleNoise(s.title).toLowerCase().trim()}|'
          '${LyricsTrackMatcher.cleanArtistName(s.artist).toLowerCase().trim()}';
      groups.putIfAbsent(key, () => []).add(s);
    }
    final out = <_NeteaseSong>[];
    for (final g in groups.values) {
      if (targetDuration != null && targetDuration > Duration.zero) {
        g.sort((a, b) {
          final da = a.duration == null
              ? 999999
              : (a.duration!.inMilliseconds - targetDuration.inMilliseconds)
                    .abs();
          final db = b.duration == null
              ? 999999
              : (b.duration!.inMilliseconds - targetDuration.inMilliseconds)
                    .abs();
          return da.compareTo(db);
        });
      }
      out.add(g.first);
    }
    return out;
  }

  /// Removes NetEase composer/arranger header lines (`作词 : ...`, `作曲 : ...`)
  /// so lyrics start cleanly on the actual song lines.
  static String _stripMetadataCredits(String raw) {
    final creditLine = RegExp(
      r'^(?:\[\d{2}:\d{2}(?:\.\d{1,3})?\])?\s*(?:作词|作曲|编曲|制作人|混音|母带|录音|出品|词|曲)\s*[:：].*$',
    );
    final kept = <String>[];
    for (final line in raw.split('\n')) {
      if (creditLine.hasMatch(line.trim())) continue;
      kept.add(line);
    }
    return kept.join('\n').trim();
  }

  static Map<String, dynamic> _decodeMap(dynamic data) {
    final decoded = data is String ? jsonDecode(data) : data;
    if (decoded is! Map) throw const FormatException('Expected JSON map');
    return decoded.map((k, v) => MapEntry(k.toString(), v));
  }

  static LyricsProviderResult _statusFailure(int? status) {
    if (status == 429 || (status != null && status >= 500)) {
      return LyricsProviderTemporaryFailure(code: 'netease_http_$status');
    }
    return const LyricsProviderNotFound();
  }
}

class _NeteaseSong {
  const _NeteaseSong({
    required this.id,
    required this.title,
    required this.artist,
    this.album,
    this.duration,
  });

  final String id;
  final String title;
  final String artist;
  final String? album;
  final Duration? duration;

  LyricsTrackCandidate get candidate => LyricsTrackCandidate(
    sourceId: id,
    title: title,
    artist: artist,
    album: album,
    duration: duration,
  );
}
