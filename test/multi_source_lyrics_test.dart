import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/lyrics/lyrics_config.dart';
import 'package:owlsonic/core/services/lyrics/lyrics_resolver.dart';
import 'package:owlsonic/layers/data/datasources/lyrics/lrclib_lyrics_provider.dart';
import 'package:owlsonic/layers/data/datasources/lyrics/netease_lyrics_provider.dart';
import 'package:owlsonic/layers/data/datasources/lyrics/ovh_lyrics_provider.dart';
import 'package:owlsonic/layers/domain/entities/artist.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_lyrics.dart';
import 'package:owlsonic/layers/domain/repositories/lyrics_provider.dart';
import 'package:owlsonic/layers/domain/repositories/track_lyrics_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:owlsonic/layers/domain/services/lyrics_track_matcher.dart';

class _RouteAdapter implements HttpClientAdapter {
  _RouteAdapter(this._handler);
  final ResponseBody Function(RequestOptions options) _handler;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => _handler(options);

  @override
  void close({bool force = false}) {}
}

class _NoopTrackRepo implements TrackRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _NoopLyricsRepo implements TrackLyricsRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  const matcher = LyricsTrackMatcher();

  test(
    'cleans nested explicit brackets, feat tags, SoundCloud @handles, and blonded alias',
    () {
      // 1. Nested parentheses: New Slaves (Album Version (Explicit))
      final newSlavesReq = LyricsRequest(
        trackId: '1',
        title: 'New Slaves (Album Version (Explicit))',
        artists: const ['Kanye West'],
        duration: const Duration(milliseconds: 256117),
      );
      expect(
        matcher.buildSearchCandidate(newSlavesReq),
        const LyricsSearchCandidate(title: 'New Slaves', artist: 'Kanye West'),
      );
      final newSlavesMatch = matcher.match(newSlavesReq, const [
        LyricsTrackCandidate(
          sourceId: 'lrc-1',
          title: 'New Slaves',
          artist: 'Kanye West',
          duration: Duration(seconds: 256),
        ),
      ]);
      expect(newSlavesMatch.disposition, LyricsMatchDisposition.accepted);

      // 2. Channel moniker `blonded` -> `Frank Ocean`
      final ivyReq = LyricsRequest(
        trackId: '2',
        title: 'Ivy',
        artists: const ['blonded'],
        duration: const Duration(milliseconds: 249220),
      );
      expect(
        matcher.buildSearchCandidate(ivyReq),
        const LyricsSearchCandidate(title: 'Ivy', artist: 'Frank Ocean'),
      );
      final ivyMatch = matcher.match(ivyReq, const [
        LyricsTrackCandidate(
          sourceId: 'lrc-2',
          title: 'Ivy',
          artist: 'Frank Ocean',
          duration: Duration(seconds: 249),
        ),
      ]);
      expect(ivyMatch.disposition, LyricsMatchDisposition.accepted);

      // 3. `(feat. LILDRUGHILL)` + multi-artist credit
      final rocketReq = LyricsRequest(
        trackId: '3',
        title: 'A A A (feat. LILDRUGHILL)',
        artists: const ['ROCKET'],
        duration: const Duration(milliseconds: 173162),
      );
      expect(
        matcher.buildSearchCandidate(rocketReq),
        const LyricsSearchCandidate(title: 'A A A', artist: 'ROCKET'),
      );
      final rocketMatch = matcher.match(rocketReq, const [
        LyricsTrackCandidate(
          sourceId: 'lrc-3',
          title: 'A A A',
          artist: 'ROCKET, LILDRUGHILL',
          duration: Duration(seconds: 173),
        ),
      ]);
      expect(rocketMatch.disposition, LyricsMatchDisposition.accepted);

      // 4. SoundCloud embedded artist + producer bracket with @handle uploader
      final aquakeyReq = LyricsRequest(
        trackId: '4',
        title: 'AQUAKEY - ALONE (glorykeyz & aquagwap)',
        artists: const ['@aquagwap'],
        duration: const Duration(milliseconds: 128349),
      );
      expect(
        matcher.buildSearchCandidate(aquakeyReq),
        const LyricsSearchCandidate(title: 'ALONE', artist: 'AQUAKEY'),
      );
    },
  );

  test(
    'LrclibLyricsProvider collapses duplicate crowd-uploads of the same song instead of marking ambiguous',
    () async {
      final dio = Dio()
        ..httpClientAdapter = _RouteAdapter((options) {
          if (options.uri.path == '/api/get') {
            return ResponseBody.fromString(
              jsonEncode({'code': 404}),
              404,
              headers: {
                Headers.contentTypeHeader: ['application/json'],
              },
            );
          }
          return ResponseBody.fromString(
            jsonEncode([
              {
                'id': 101,
                'trackName': 'White Ferrari',
                'artistName': 'Frank Ocean',
                'albumName': 'Blonde',
                'duration': 248.8,
                'instrumental': false,
                'plainLyrics': 'Bad luck to talk',
                'syncedLyrics': null,
              },
              {
                'id': 102,
                'trackName': 'White Ferrari',
                'artistName': 'Frank Ocean',
                'albumName': 'Blonde',
                'duration': 249.0,
                'instrumental': false,
                'plainLyrics': 'Bad luck to talk\nOn these rides',
                'syncedLyrics':
                    '[00:14.00]Bad luck to talk\n[00:18.00]On these rides',
              },
            ]),
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json'],
            },
          );
        });

      final provider = LrclibLyricsProvider(
        dio: dio,
        minimumRequestInterval: Duration.zero,
        enableBroadQueryFallback: true,
      );

      final result = await provider.resolve(
        LyricsRequest(
          trackId: 'wf',
          title: 'White Ferrari',
          artists: const ['blonded'],
          duration: const Duration(milliseconds: 248802),
        ),
      );

      expect(result, isA<LyricsProviderFound>());
      final found = result as LyricsProviderFound;
      expect(found.sourceId, '102');
      expect(found.syncedText, contains('[00:14.00]Bad luck to talk'));
    },
  );

  test(
    'NeteaseLyricsProvider, OvhLyricsProvider, and resolveTransient resolve synced and plain lyrics for streaming tracks',
    () async {
      final neteaseDio = Dio()
        ..httpClientAdapter = _RouteAdapter((options) {
          if (options.uri.path.contains('/api/search/get/web')) {
            return ResponseBody.fromString(
              jsonEncode({
                'result': {
                  'songs': [
                    {
                      'id': 9988,
                      'name': 'No Trust',
                      'artists': [
                        {'name': 'Aquakey'},
                      ],
                      'album': {'name': 'No Trust'},
                      'duration': 183323,
                    },
                  ],
                },
              }),
              200,
            );
          }
          return ResponseBody.fromString(
            jsonEncode({
              'lrc': {
                'lyric':
                    '[00:00.00] 作词 : Aquakey\n[00:10.50]First synced line\n[00:14.00]Second synced line',
              },
            }),
            200,
          );
        });

      final ovhDio = Dio()
        ..httpClientAdapter = _RouteAdapter((_) {
          return ResponseBody.fromString(
            jsonEncode({
              'lyrics': 'Plain fallback line 1\nPlain fallback line 2',
            }),
            200,
          );
        });

      final resolver = LyricsResolver(
        tracks: _NoopTrackRepo(),
        lyrics: _NoopLyricsRepo(),
        providers: [
          NeteaseLyricsProvider(dio: neteaseDio),
          OvhLyricsProvider(dio: ovhDio),
        ],
        config: LyricsConfig(),
      );

      final virtualTrack = Track(
        id: 'provider:youtube:abc123',
        title: 'No Trust',
        artists: const [Artist(id: 'a1', name: 'Aquakey')],
        duration: const Duration(milliseconds: 183323),
        addedAt: DateTime.utc(2026),
        source: const Source(
          type: SourceType.youtube,
          originalUrl: 'https://youtube.com/watch?v=abc123',
        ),
      );

      final resolved = await resolver.resolveTransient(virtualTrack);
      expect(resolved, isNotNull);
      expect(resolved!.source, LyricsSource.netease);
      expect(resolved.syncedText, contains('[00:10.50]First synced line'));
      expect(resolved.plainText, isNot(contains('作词')));
    },
  );
}
