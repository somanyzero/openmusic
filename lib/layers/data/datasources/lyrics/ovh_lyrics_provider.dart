import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:owlsonic/layers/domain/entities/track_lyrics.dart';
import 'package:owlsonic/layers/domain/repositories/lyrics_provider.dart';
import 'package:owlsonic/layers/domain/services/lyrics_track_matcher.dart';

/// Plain-text fallback lyrics provider backed by `api.lyrics.ovh` when synced
/// providers (`LRCLIB`, `NetEase`) do not have a song.
class OvhLyricsProvider implements LyricsProvider {
  OvhLyricsProvider({
    Dio? dio,
    LyricsTrackMatcher matcher = const LyricsTrackMatcher(),
    this.baseUrl = 'https://api.lyrics.ovh',
    this.requestTimeout = const Duration(seconds: 8),
  }) : _dio =
           dio ??
           Dio(
             BaseOptions(
               connectTimeout: requestTimeout,
               receiveTimeout: requestTimeout,
               sendTimeout: requestTimeout,
             ),
           ),
       _matcher = matcher;

  final Dio _dio;
  final LyricsTrackMatcher _matcher;
  final String baseUrl;
  final Duration requestTimeout;

  @override
  LyricsSource get source => LyricsSource.lyricsOvh;

  @override
  Future<LyricsProviderResult> resolve(LyricsRequest request) async {
    final search = _matcher.buildSearchCandidate(request);
    if (search.title.isEmpty || search.artist.isEmpty) {
      return const LyricsProviderNotFound();
    }

    try {
      final base = baseUrl.replaceFirst(RegExp(r'/$'), '');
      final artistSeg = Uri.encodeComponent(search.artist);
      final titleSeg = Uri.encodeComponent(search.title);
      final response = await _dio.get<dynamic>(
        '$base/v1/$artistSeg/$titleSeg',
        options: Options(
          responseType: ResponseType.plain,
          validateStatus: (_) => true,
        ),
      );
      if (response.statusCode == 404) {
        return const LyricsProviderNotFound();
      }
      if (response.statusCode != 200) {
        if (response.statusCode == 429 || (response.statusCode ?? 0) >= 500) {
          return LyricsProviderTemporaryFailure(
            code: 'ovh_http_${response.statusCode}',
          );
        }
        return const LyricsProviderNotFound();
      }
      final raw = response.data;
      final map = raw is String ? jsonDecode(raw) : raw;
      if (map is! Map) return const LyricsProviderNotFound();
      final text = (map['lyrics'] as String?)
          ?.replaceFirst(
            RegExp(r'^Paroles de la chanson[^\n]*\n+', caseSensitive: false),
            '',
          )
          .replaceAll('\r\n', '\n')
          .replaceAll('\r', '\n')
          .trim();
      if (text == null || text.isEmpty) return const LyricsProviderNotFound();
      return LyricsProviderFound(
        plainText: text,
        sourceId: '${search.artist}:${search.title}',
        matchConfidence: 0.94,
        matchedTitle: search.title,
        matchedArtist: search.artist,
      );
    } on DioException catch (e) {
      return LyricsProviderTemporaryFailure(
        code: 'ovh_network',
        details: e.type.name,
      );
    } catch (_) {
      return const LyricsProviderNotFound();
    }
  }
}
