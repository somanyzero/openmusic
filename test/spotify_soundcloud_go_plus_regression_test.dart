import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_parser/http_parser.dart';
import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/core/network/retry_policy.dart';
import 'package:owlsonic/core/services/download/download_worker.dart';
import 'package:owlsonic/core/services/track_source_resolver.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/download_task/drift/download_task_drift_local_source.dart';
import 'package:owlsonic/layers/data/datasources/local/track/drift/track_drift_local_source.dart';
import 'package:owlsonic/layers/data/datasources/remote/soundcloud_track_source.dart';
import 'package:owlsonic/layers/data/datasources/remote/spotify_track_source.dart';
import 'package:owlsonic/layers/data/datasources/remote/youtube_track_source.dart';
import 'package:owlsonic/layers/data/repositories/download_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/search_source_impl.dart';
import 'package:owlsonic/layers/data/repositories/track_download_completion_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/track_ingestion_repository_impl.dart';
import 'package:owlsonic/layers/data/repositories/track_repository_impl.dart';
import 'package:owlsonic/layers/domain/entities/artist.dart';
import 'package:owlsonic/layers/domain/entities/operation_cancellation.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/repositories/track_source.dart';
import 'package:owlsonic/layers/domain/usecases/complete_track_download_use_case.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

Video _ytVideo({
  required String id,
  required String title,
  required String author,
  Duration? duration,
  String description = '',
}) => Video(
  VideoId(id),
  title,
  author,
  ChannelId('UC1234567890123456789012'),
  DateTime.utc(2016, 8, 20),
  '2016-08-20',
  DateTime.utc(2016, 8, 20),
  description,
  duration,
  ThumbnailSet(id),
  const [],
  const Engagement(1000000, 10000, 0),
  false,
);

class _JsonHttpAdapter implements HttpClientAdapter {
  _JsonHttpAdapter(this.responder);
  final ({int status, Object body, Map<String, List<String>>? headers})
  Function(RequestOptions options)
  responder;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final reply = responder(options);
    final text = reply.body is String
        ? reply.body as String
        : jsonEncode(reply.body);
    return ResponseBody.fromString(
      text,
      reply.status,
      headers:
          reply.headers ??
          {
            Headers.contentTypeHeader: [
              reply.body is String
                  ? Headers.textPlainContentType
                  : Headers.jsonContentType,
            ],
          },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _StubYoutubeSource extends YoutubeTrackSource {
  _StubYoutubeSource({this.onSearch, this.onDownload});

  final Future<List<Video>> Function(String query)? onSearch;
  final Future<String> Function(TrackPreview track)? onDownload;
  final List<String> queries = [];
  final List<String> downloadedIds = [];

  @override
  Future<List<Video>> search(String query, {int limit = 10}) async {
    queries.add(query);
    if (onSearch != null) return onSearch!(query);
    return const [];
  }

  @override
  Future<String> download(
    TrackPreview track, {
    OperationCancellation? cancellation,
  }) async {
    downloadedIds.add(track.id);
    if (onDownload != null) return onDownload!(track);
    return 'yt_${track.id}.m4a';
  }
}

class _MemorySink implements IOSink {
  final bytes = <int>[];

  @override
  void add(List<int> data) => bytes.addAll(data);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('SpotifyYoutubeMatcher — Frank Ocean & Kanye West edge cases', () {
    const matcher = SpotifyYoutubeMatcher();

    test(
      'matches Frank Ocean tracks on official "Blonded" channel while rejecting unrelated same-title uploads',
      () {
        const nights = SpotifyTrackMetadata(
          id: 'sp-nights',
          title: 'Nights',
          artists: ['Frank Ocean'],
          url: 'https://open.spotify.com/track/sp-nights',
          duration: Duration(seconds: 307),
        );
        final unrelated = _ytVideo(
          id: 'wrong111111',
          title: 'Nights',
          author: 'Random Indie Band',
          duration: const Duration(seconds: 307),
        );
        final blondedOfficial = _ytVideo(
          id: 'r4l9bFqgMaQ',
          title: 'Nights',
          author: 'Blonded',
          duration: const Duration(seconds: 307),
        );

        expect(matcher.best(nights, [unrelated]), isNull);
        expect(
          matcher.best(nights, [unrelated, blondedOfficial]),
          same(blondedOfficial),
        );
      },
    );

    test(
      'matches YouTube Art Track via "Provided to YouTube" description credit',
      () {
        const whiteFerrari = SpotifyTrackMetadata(
          id: 'sp-wf',
          title: 'White Ferrari',
          artists: ['Frank Ocean'],
          url: 'https://open.spotify.com/track/sp-wf',
          duration: Duration(seconds: 248),
        );
        final artTrack = _ytVideo(
          id: 'Dlz_XHeUUis',
          title: 'White Ferrari',
          author: 'Boys Dont Cry Label',
          duration: const Duration(seconds: 249),
          description:
              "Provided to YouTube by Boys Don't Cry\n\nWhite Ferrari · Frank Ocean\n\nBlonde",
        );

        expect(matcher.best(whiteFerrari, [artTrack]), same(artTrack));
      },
    );

    test(
      r'matches Kanye West tracks across "Ye" alias, ¥$, VEVO channel, remasters, and 5-artist posse cuts',
      () {
        // 1. "Ye" official artist channel + featured artist omitted on YouTube.
        const runaway = SpotifyTrackMetadata(
          id: 'sp-runaway',
          title: 'Runaway',
          artists: ['Kanye West', 'Pusha T'],
          url: 'https://open.spotify.com/track/sp-runaway',
          duration: Duration(seconds: 548),
        );
        final yeRunaway = _ytVideo(
          id: 'Bm5iA4Zupek',
          title: 'Runaway',
          author: 'Ye',
          duration: const Duration(seconds: 548),
        );
        expect(matcher.best(runaway, [yeRunaway]), same(yeRunaway));

        // 2. 5-artist posse cut ("Monster") where YouTube Topic only lists Kanye West.
        const monster = SpotifyTrackMetadata(
          id: 'sp-monster',
          title: 'Monster',
          artists: [
            'Kanye West',
            'JAY-Z',
            'Rick Ross',
            'Nicki Minaj',
            'Bon Iver',
          ],
          url: 'https://open.spotify.com/track/sp-monster',
          duration: Duration(seconds: 379),
        );
        final topicMonster = _ytVideo(
          id: 'monster1234',
          title: 'Monster',
          author: 'Kanye West - Topic',
          duration: const Duration(seconds: 379),
        );
        expect(matcher.best(monster, [topicMonster]), same(topicMonster));

        // 3. Concatenated VEVO handle + Visualizer/Remaster suffixes.
        const stronger = SpotifyTrackMetadata(
          id: 'sp-stronger',
          title: 'Stronger - Remastered 2021',
          artists: ['Kanye West'],
          url: 'https://open.spotify.com/track/sp-stronger',
          duration: Duration(seconds: 312),
        );
        final vevoStronger = _ytVideo(
          id: 'PsO6ZnUZI0g',
          title: 'Stronger (Visualizer)',
          author: 'KanyeWestVEVO',
          duration: const Duration(seconds: 312),
        );
        expect(matcher.best(stronger, [vevoStronger]), same(vevoStronger));

        // 4. ¥$ & Ty Dolla $ign currency/dollar symbols.
        const carnival = SpotifyTrackMetadata(
          id: 'sp-carnival',
          title: 'CARNIVAL',
          artists: [r'¥$', 'Kanye West', r'Ty Dolla $ign'],
          url: 'https://open.spotify.com/track/sp-carnival',
          duration: Duration(seconds: 264),
        );
        final ysVideo = _ytVideo(
          id: 'carnival123',
          title: 'CARNIVAL (Official Audio)',
          author: 'Ye - Topic',
          duration: const Duration(seconds: 264),
        );
        expect(matcher.best(carnival, [ysVideo]), same(ysVideo));
      },
    );

    test(
      'matches censored asterisk titles ("Ni**as In Paris") and rejects Pt. 1 vs Pt. 2 or sped/slowed edits',
      () {
        const paris = SpotifyTrackMetadata(
          id: 'sp-paris',
          title: 'Ni**as In Paris',
          artists: ['JAY-Z', 'Kanye West'],
          url: 'https://open.spotify.com/track/sp-paris',
          duration: Duration(seconds: 219),
        );
        final uncensored = _ytVideo(
          id: 'gG_dA32oH44',
          title: 'Niggas In Paris',
          author: 'JAY-Z - Topic',
          duration: const Duration(seconds: 219),
        );
        expect(matcher.best(paris, [uncensored]), same(uncensored));

        const fsmhPt1 = SpotifyTrackMetadata(
          id: 'sp-pt1',
          title: 'Father Stretch My Hands Pt. 1',
          artists: ['Kanye West'],
          url: 'https://open.spotify.com/track/sp-pt1',
          duration: Duration(seconds: 136),
        );
        final pt2Wrong = _ytVideo(
          id: 'pt2video123',
          title: 'Pt. 2',
          author: 'Kanye West - Topic',
          duration: const Duration(seconds: 131),
        );
        final fsmhPt2Wrong = _ytVideo(
          id: 'fsmhpt21234',
          title: 'Father Stretch My Hands Pt. 2',
          author: 'Kanye West - Topic',
          duration: const Duration(seconds: 131),
        );
        final spedUp = _ytVideo(
          id: 'spedup12345',
          title: 'Father Stretch My Hands Pt. 1 (Sped Up)',
          author: 'Kanye West',
          duration: const Duration(seconds: 136),
        );
        final pt1Right = _ytVideo(
          id: 'fsmhpt11234',
          title: 'Father Stretch My Hands Pt. 1',
          author: 'Kanye West - Topic',
          duration: const Duration(seconds: 136),
        );

        expect(matcher.best(fsmhPt1, [pt2Wrong, fsmhPt2Wrong, spedUp]), isNull);
        expect(
          matcher.best(fsmhPt1, [fsmhPt2Wrong, spedUp, pt1Right]),
          same(pt1Right),
        );
      },
    );

    test(
      'matches SoundCloud reposts where artist+title sit in candidate.title under an archive username',
      () {
        const ivy = SpotifyTrackMetadata(
          id: 'sp-ivy',
          title: 'Ivy',
          artists: ['Frank Ocean'],
          url: 'https://open.spotify.com/track/sp-ivy',
          duration: Duration(seconds: 249),
        );
        const scRepost = TrackPreview(
          id: 'sc-ivy-full',
          title: 'Frank Ocean - Ivy',
          artist: 'blonde-archive-uploads',
          duration: Duration(seconds: 249),
          source: SourceType.soundcloud,
          originalUrl: 'https://soundcloud.com/blonde-archive/frank-ocean-ivy',
          urlFile: '',
        );

        expect(matcher.bestPreview(ivy, [scRepost]), same(scRepost));
      },
    );
  });

  group('SoundCloud Go+ detection, search, and embedded artist fallback', () {
    test(
      'detects SUB_HIGH_TIER / 30s truncated Go+ tracks even without /preview/ URL and falls back to full YouTube audio',
      () async {
        final subHighTierTrack = <String, dynamic>{
          'id': 909090,
          'kind': 'track',
          'title': 'Flashing Lights',
          'permalink_url': 'https://soundcloud.com/kanyewest/flashing-lights',
          'policy': 'MONETIZE',
          'monetization_model': 'SUB_HIGH_TIER',
          'streamable': true,
          'duration': 30000,
          'full_duration': 237000,
          'user': {'id': 1, 'username': 'Kanye West'},
          'media': {
            'transcodings': [
              {
                // Looks like a normal progressive URL, NOT /preview/, snipped: false.
                'url':
                    'https://api-v2.soundcloud.com/media/soundcloud:tracks:909090/abc/stream/progressive',
                'snipped': false,
                'format': {
                  'protocol': 'progressive',
                  'mime_type': 'audio/mpeg',
                },
              },
            ],
          },
        };

        final dio = Dio()
          ..httpClientAdapter = _JsonHttpAdapter((opts) {
            if (opts.path.contains('/resolve') ||
                opts.path.contains('/tracks/909090')) {
              return (status: 200, body: subHighTierTrack, headers: null);
            }
            return (status: 200, body: 'client_id:"cid"', headers: null);
          });

        final yt = _StubYoutubeSource(
          onSearch: (_) async => [
            _ytVideo(
              id: 'ila-hAUXR5U',
              title: 'Flashing Lights',
              author: 'Kanye West - Topic',
              duration: const Duration(seconds: 238),
            ),
          ],
        );
        final sc = SoundcloudTrackSource(
          dio: dio,
          youtube: yt,
          fallbackSearchSpacing: Duration.zero,
        )..invalidateClientId();

        final resolved = await sc.resolve(
          'https://soundcloud.com/kanyewest/flashing-lights',
        );

        expect(resolved.firstTrack.duration, const Duration(seconds: 237));
        expect(resolved.firstTrack.media?.type, SourceType.youtube);
        expect(resolved.firstTrack.media?.id, 'ila-hAUXR5U');
      },
    );

    test(
      'matches Go+ / blocked SoundCloud track when uploader is handle ("blonded") and artist is embedded in title',
      () async {
        final repostBlocked = <String, dynamic>{
          'id': 777111,
          'kind': 'track',
          'title': 'Frank Ocean - Chanel',
          'permalink_url': 'https://soundcloud.com/blonded-radio/chanel',
          'policy': 'SNIP',
          'access': 'preview',
          'duration': 30000,
          'full_duration': 210000,
          'user': {'id': 77, 'username': 'blonded-radio-official'},
          'media': {'transcodings': const []},
        };

        final dio = Dio()
          ..httpClientAdapter = _JsonHttpAdapter((opts) {
            if (opts.path.contains('/resolve') ||
                opts.path.contains('/tracks/777111')) {
              return (status: 200, body: repostBlocked, headers: null);
            }
            return (status: 200, body: 'client_id:"cid"', headers: null);
          });

        final yt = _StubYoutubeSource(
          onSearch: (query) async {
            if (query.startsWith('Frank Ocean Chanel')) {
              return [
                _ytVideo(
                  id: 'XnbsIl2BnWw',
                  title: 'Chanel',
                  author: 'Blonded',
                  duration: const Duration(seconds: 210),
                ),
              ];
            }
            return const [];
          },
        );
        final sc = SoundcloudTrackSource(
          dio: dio,
          youtube: yt,
          fallbackSearchSpacing: Duration.zero,
        )..invalidateClientId();

        final resolved = await sc.resolve(
          'https://soundcloud.com/blonded-radio/chanel',
        );

        expect(resolved.firstTrack.media?.type, SourceType.youtube);
        expect(resolved.firstTrack.media?.id, 'XnbsIl2BnWw');
        expect(yt.queries.first, 'Frank Ocean Chanel audio');
      },
    );

    test(
      'SearchSourceImpl surfaces Go+ tracks with full_duration in user search but excludes them when onlyFullStream is true',
      () async {
        final scDio = Dio()
          ..httpClientAdapter = _JsonHttpAdapter(
            (_) => (status: 200, body: 'client_id:"cid"', headers: null),
          );
        final scSource = SoundcloudTrackSource(
          dio: scDio,
          retryPolicy: RetryPolicy(delay: (_) async {}),
        )..invalidateClientId();

        final searchDio = Dio()
          ..httpClientAdapter = _JsonHttpAdapter(
            (_) => (
              status: 200,
              headers: null,
              body: {
                'collection': [
                  {
                    'id': 278493021,
                    'title': 'Pink + White',
                    'permalink_url':
                        'https://soundcloud.com/frankocean/pink-white',
                    'policy': 'SNIP',
                    'access': 'preview',
                    'monetization_model': 'SUB_HIGH_TIER',
                    'duration': 30000,
                    'full_duration': 184000,
                    'user': {'id': 999, 'username': 'blonded'},
                    'publisher_metadata': {
                      'artist': 'Frank Ocean',
                      'album_title': 'Blonde',
                    },
                    'media': {'transcodings': const []},
                  },
                  {
                    'id': 555000,
                    'title': 'Frank Ocean - Pink + White (Full)',
                    'permalink_url': 'https://soundcloud.com/archive/pw',
                    'policy': 'ALLOW',
                    'streamable': true,
                    'duration': 184000,
                    'user': {'id': 12, 'username': 'archive'},
                    'media': {
                      'transcodings': [
                        {
                          'url':
                              'https://api-v2.soundcloud.com/media/soundcloud:tracks:555000/stream/progressive',
                          'snipped': false,
                          'format': {
                            'protocol': 'progressive',
                            'mime_type': 'audio/mpeg',
                          },
                        },
                      ],
                    },
                  },
                ],
              },
            ),
          );

        final yt = _StubYoutubeSource();
        final searchRepo = SearchSourceImpl(
          soundcloudTrackSource: scSource,
          youtubeTrackSource: yt,
          dio: searchDio,
          retryPolicy: RetryPolicy(delay: (_) async {}),
        );

        // User-facing search shows both Go+ (with real 3:04 duration & Frank Ocean) and free upload.
        final external = await searchRepo.searchExternal('Frank Ocean');
        expect(external.map((t) => t.id), ['278493021', '555000']);
        expect(external.first.artist, 'Frank Ocean');
        expect(external.first.album, 'Blonde');
        expect(external.first.duration, const Duration(seconds: 184));

        // Audio fallback search strictly filters out Go+ preview track!
        final strictFull = await searchRepo.searchSoundCloud(
          'Frank Ocean',
          onlyFullStream: true,
        );
        expect(strictFull.map((t) => t.id), ['555000']);
      },
    );
  });

  group('Spotify embed, short links, and bot-check circuit breaker', () {
    test(
      'parses artists with title/subtitle fields, largest coverArt, and spotify.app.link escaped URLs',
      () async {
        final embedHtml =
            '<html><script id="__NEXT_DATA__" type="application/json">'
            '${jsonEncode({
              'props': {
                'pageProps': {
                  'state': {
                    'data': {
                      'entity': {
                        'type': 'track',
                        'uri': 'spotify:track:3xKsf9qdS1CyvXSMEid6g8',
                        'title': 'Pink + White',
                        'artists': [
                          {'title': 'Frank Ocean', 'uri': 'spotify:artist:2h93pZq0e7k5yf4dywlkpM'},
                        ],
                        'duration_ms': 184516,
                        'coverArt': {
                          'sources': [
                            {'url': 'https://i.scdn.co/image/64', 'width': 64},
                            {'url': 'https://i.scdn.co/image/640', 'width': 640},
                          ],
                        },
                      },
                    },
                  },
                },
              },
            })}</script></html>';

        final dio = Dio(BaseOptions(responseType: ResponseType.plain))
          ..httpClientAdapter = _JsonHttpAdapter((opts) {
            if (opts.uri.host == 'spotify.app.link') {
              return (
                status: 200,
                body:
                    r'<script>window.__DATA={"url":"https:\/\/open.spotify.com\/track\/3xKsf9qdS1CyvXSMEid6g8"};</script>',
                headers: null,
              );
            }
            if (opts.uri.path == '/embed/track/3xKsf9qdS1CyvXSMEid6g8') {
              return (status: 200, body: embedHtml, headers: null);
            }
            if (opts.uri.path == '/embed/track/shellOnly') {
              return (
                status: 200,
                body: '<html><body></body></html>',
                headers: null,
              );
            }
            if (opts.uri.path == '/oembed') {
              return (
                status: 200,
                body: {
                  'title': 'Pink + White',
                  'author_name': 'Frank Ocean',
                  'thumbnail_url': 'https://i.scdn.co/image/oembed640',
                },
                headers: null,
              );
            }
            return (status: 404, body: 'not found', headers: null);
          });

        final yt = _StubYoutubeSource(
          onSearch: (_) async => [
            _ytVideo(
              id: 'uzS3WG6__G4',
              title: 'Pink + White',
              author: 'Blonded',
              duration: const Duration(seconds: 185),
            ),
          ],
        );

        final spotify = SpotifyTrackSource(
          youtube: yt,
          dio: dio,
          searchSpacing: Duration.zero,
        );

        final resolved = await spotify.resolve(
          'https://spotify.app.link/branchShortCode',
        );

        expect(resolved.firstTrack.artist, 'Frank Ocean');
        expect(resolved.firstTrack.artworkUrl, 'https://i.scdn.co/image/640');
        expect(yt.queries.first, 'Frank Ocean Pink + White audio');

        // oEmbed fallback recovers metadata + video duration when embed HTML lacks __NEXT_DATA__.
        final fromOembed = await spotify.resolve(
          'https://open.spotify.com/track/shellOnly',
        );
        expect(fromOembed.firstTrack.title, 'Pink + White');
        expect(fromOembed.firstTrack.artist, 'Frank Ocean');
        expect(
          fromOembed.firstTrack.artworkUrl,
          'https://i.scdn.co/image/oembed640',
        );
        expect(fromOembed.firstTrack.duration, const Duration(seconds: 185));
      },
    );

    test(
      'circuit-breaks YouTube searches across playlist batches once botCheck is confirmed',
      () async {
        final playlistHtml =
            '<html><script id="__NEXT_DATA__" type="application/json">'
            '${jsonEncode({
              'props': {
                'pageProps': {
                  'state': {
                    'data': {
                      'entity': {
                        'type': 'playlist',
                        'name': 'Ye & Frank',
                        'trackList': [
                          for (var i = 1; i <= 6; i++) {'uri': 'spotify:track:t$i', 'title': 'Song $i', 'subtitle': 'Kanye West', 'duration': 200000, 'entityType': 'track'},
                        ],
                      },
                    },
                  },
                },
              },
            })}</script></html>';

        final dio = Dio(BaseOptions(responseType: ResponseType.plain))
          ..httpClientAdapter = _JsonHttpAdapter(
            (_) => (status: 200, body: playlistHtml, headers: null),
          );

        final yt = _StubYoutubeSource(
          onSearch: (_) async => throw const YouTubeFailure(botCheck: true),
        );
        final dummySc = SoundcloudTrackSource();
        final spotify = SpotifyTrackSource(
          youtube: yt,
          soundcloud: dummySc,
          soundcloudSearch: (query) async => [
            TrackPreview(
              id: 'sc-${query.hashCode}',
              title: query.replaceFirst('Kanye West ', ''),
              artist: 'Kanye West',
              duration: const Duration(seconds: 200),
              source: SourceType.soundcloud,
              originalUrl: 'https://soundcloud.com/ye/song',
              urlFile: '',
            ),
          ],
          dio: dio,
          searchSpacing: Duration.zero,
        );

        final resolved = await spotify.resolve(
          'https://open.spotify.com/user/someone/playlist/p123',
        );

        expect(resolved.tracks, hasLength(6));
        // Only the first batch of 3 tracks hits YouTube; batch 2 skips YouTube immediately.
        expect(yt.queries.length, 3);
      },
    );
  });

  group('DownloadWorker multi-candidate & Go+ cross-source recovery', () {
    test(
      'SoundCloud Go+ track switches to 2nd YouTube candidate when 1st video is age-restricted',
      () async {
        final db = AppDatabase(NativeDatabase.memory());
        addTearDown(db.close);
        final localTracks = TrackDriftLocalSource(db);
        final ingestion = TrackIngestionRepositoryImpl(
          database: db,
          trackLocalDataSource: localTracks,
        );
        final tasks = DownloadTaskRepositoryImpl(
          localDataSource: DownloadTaskDriftLocalSource(db),
        );

        // Ingest a SoundCloud Go+ track initially matched to age-gated video "ageGatedVid1".
        await ingestion.ingestRemote(
          Track(
            id: 'sc-goplus-1',
            contentIdentity: 'youtube:ageGatedVd1',
            title: 'Runaway',
            artists: const [Artist(id: 'sc:ye', name: 'Kanye West')],
            duration: const Duration(seconds: 548),
            source: const Source(
              type: SourceType.soundcloud,
              originalUrl: 'https://soundcloud.com/kanyewest/runaway',
              media: MediaLocator(
                type: SourceType.youtube,
                id: 'ageGatedVd1',
                url: 'https://www.youtube.com/watch?v=ageGatedVd1',
              ),
            ),
            addedAt: DateTime.utc(2026),
          ),
        );

        final yt = _StubYoutubeSource(
          onSearch: (_) async => [
            _ytVideo(
              id: 'ageGatedVd1',
              title: 'Runaway (Explicit Video)',
              author: 'KanyeWestVEVO',
              duration: const Duration(seconds: 548),
            ),
            _ytVideo(
              id: 'cleanTopcV2',
              title: 'Runaway',
              author: 'Ye',
              duration: const Duration(seconds: 548),
            ),
          ],
          onDownload: (preview) async {
            if (preview.id == 'ageGatedVd1') {
              throw const YouTubeFailure(botCheck: false);
            }
            return 'yt_${preview.id}.m4a';
          },
        );
        final sc = SoundcloudTrackSource(
          youtube: yt,
          fallbackSearchSpacing: Duration.zero,
        );
        final worker = DownloadWorker(
          downloadRepository: tasks,
          trackResolver: TrackSourceResolver([sc, yt]),
          completeDownload: CompleteTrackDownloadUseCase(
            TrackDownloadCompletionRepositoryImpl(db),
          ),
          trackRepository: TrackRepositoryImpl(localDataSource: localTracks),
        );
        addTearDown(worker.stop);

        final done = tasks.watchAll().firstWhere((q) => q.isEmpty);
        final running = worker.startProcessing();
        await done.timeout(const Duration(seconds: 5));
        await worker.stop();
        await running;

        expect(yt.downloadedIds, ['ageGatedVd1', 'cleanTopcV2']);
        final saved = await db.select(db.trackTable).getSingle();
        expect(saved.pathToFile, 'yt_cleanTopcV2.m4a');
        expect(saved.sourceType, SourceType.soundcloud.name);
        expect(saved.mediaSourceType, SourceType.youtube.name);
        expect(saved.mediaSourceId, 'cleanTopcV2');
        expect(saved.contentIdentity, 'youtube:cleanTopcV2');
      },
    );

    test(
      'SoundCloud Go+ track falls back to free SoundCloud upload when YouTube hits IP botCheck',
      () async {
        final db = AppDatabase(NativeDatabase.memory());
        addTearDown(db.close);
        final localTracks = TrackDriftLocalSource(db);
        final ingestion = TrackIngestionRepositoryImpl(
          database: db,
          trackLocalDataSource: localTracks,
        );
        final tasks = DownloadTaskRepositoryImpl(
          localDataSource: DownloadTaskDriftLocalSource(db),
        );

        await ingestion.ingestRemote(
          Track(
            id: '278493021',
            contentIdentity: 'youtube:uzS3WG6__G4',
            title: 'Pink + White',
            artists: const [Artist(id: 'sc:fo', name: 'Frank Ocean')],
            duration: const Duration(seconds: 184),
            source: const Source(
              type: SourceType.soundcloud,
              originalUrl: 'https://soundcloud.com/frankocean/pink-white',
              media: MediaLocator(
                type: SourceType.youtube,
                id: 'uzS3WG6__G4',
                url: 'https://www.youtube.com/watch?v=uzS3WG6__G4',
              ),
            ),
            addedAt: DateTime.utc(2026),
          ),
        );

        final yt = _StubYoutubeSource(
          onDownload: (_) async => throw const YouTubeFailure(botCheck: true),
        );
        final downloadedScIds = <String>[];
        final sc = _FakeDownloadableSoundcloud(downloadedScIds);
        final spotify = SpotifyTrackSource(
          youtube: yt,
          soundcloud: sc,
          soundcloudSearch: (_) async => [
            // Even if original Go+ id leaked in, excludedIds must skip 278493021!
            const TrackPreview(
              id: '278493021',
              title: 'Pink + White',
              artist: 'Frank Ocean',
              duration: Duration(seconds: 184),
              source: SourceType.soundcloud,
              originalUrl: 'https://soundcloud.com/frankocean/pink-white',
              urlFile: '',
            ),
            const TrackPreview(
              id: 'free-reupload-888',
              title: 'Frank Ocean - Pink + White',
              artist: 'blonded-archive',
              duration: Duration(seconds: 184),
              source: SourceType.soundcloud,
              originalUrl: 'https://soundcloud.com/blonded-archive/pink-white',
              urlFile: '',
            ),
          ],
          searchSpacing: Duration.zero,
        );

        final worker = DownloadWorker(
          downloadRepository: tasks,
          trackResolver: TrackSourceResolver([sc, yt, spotify]),
          completeDownload: CompleteTrackDownloadUseCase(
            TrackDownloadCompletionRepositoryImpl(db),
          ),
          trackRepository: TrackRepositoryImpl(localDataSource: localTracks),
        );
        addTearDown(worker.stop);

        final done = tasks.watchAll().firstWhere((q) => q.isEmpty);
        final running = worker.startProcessing();
        await done.timeout(const Duration(seconds: 5));
        await worker.stop();
        await running;

        expect(downloadedScIds, ['free-reupload-888']);
        final saved = await db.select(db.trackTable).getSingle();
        expect(saved.pathToFile, 'sc_free-reupload-888.mp3');
        expect(saved.sourceType, SourceType.soundcloud.name);
        expect(saved.mediaSourceType, SourceType.soundcloud.name);
        expect(saved.mediaSourceId, 'free-reupload-888');
        expect(saved.contentIdentity, 'soundcloud:free-reupload-888');
      },
    );
  });

  group('YouTube ranged fetch HTTP 206 integrity', () {
    test(
      'rejects unexpected 200 OK on a subsequent range chunk instead of corrupting audio',
      () async {
        final previousOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() async {
          await server.close(force: true);
          HttpOverrides.global = previousOverrides;
        });

        var call = 0;
        server.listen((req) async {
          call++;
          if (call == 1) {
            req.response.statusCode = 206;
            req.response.add(List<int>.filled(1000, 1));
          } else {
            // Broken CDN ignores Range and returns 200 OK with full payload!
            req.response.statusCode = 200;
            req.response.add(List<int>.filled(2000, 9));
          }
          await req.response.close();
        });

        final sink = _MemorySink();
        await expectLater(
          YoutubeTrackSource(
            streamDio: Dio(BaseOptions(responseType: ResponseType.stream)),
          ).fetchAudio(
            'vid',
            Uri.parse('http://127.0.0.1:${server.port}/audio?c=ANDROID'),
            2000,
            sink,
            null,
            chunkSize: 1000,
          ),
          throwsA(isA<ParseFailure>()),
        );
        // Only the valid first 1000-byte 206 chunk was written; the 200 OK body was rejected!
        expect(sink.bytes.length, 1000);
      },
    );
  });

  group('Live Nights (blonded/nights) encrypted-HLS & YouTube muxed MP4 fixes', () {
    test(
      'SearchSourceImpl surfaces AD_SUPPORTED cbc-encrypted-hls tracks (e.g. blonded/nights) in user search while excluding them from onlyFullStream fallback',
      () async {
        final scDio = Dio()
          ..httpClientAdapter = _JsonHttpAdapter(
            (_) => (status: 200, body: 'client_id:"cid"', headers: null),
          );
        final scSource = SoundcloudTrackSource(
          dio: scDio,
          retryPolicy: RetryPolicy(delay: (_) async {}),
        )..invalidateClientId();

        final searchDio = Dio()
          ..httpClientAdapter = _JsonHttpAdapter(
            (_) => (
              status: 200,
              headers: null,
              body: {
                'collection': [
                  {
                    'id': 342393206,
                    'title': 'Nights',
                    'permalink_url': 'https://soundcloud.com/blonded/nights',
                    'policy': 'MONETIZE',
                    'monetization_model': 'AD_SUPPORTED',
                    'streamable': true,
                    'duration': 307197,
                    'full_duration': 307151,
                    'user': {'id': 999, 'username': 'blonded'},
                    'publisher_metadata': {
                      'artist': 'Frank Ocean',
                      'album_title': 'Blonde',
                    },
                    'media': {
                      'transcodings': [
                        {
                          'url':
                              'https://api-v2.soundcloud.com/media/soundcloud:tracks:342393206/stream/hls',
                          'snipped': false,
                          'format': {
                            'protocol': 'cbc-encrypted-hls',
                            'mime_type': 'audio/mp4; codecs="mp4a.40.2"',
                          },
                        },
                        {
                          'url':
                              'https://api-v2.soundcloud.com/media/soundcloud:tracks:342393206/stream/ctr-hls',
                          'snipped': false,
                          'format': {
                            'protocol': 'ctr-encrypted-hls',
                            'mime_type': 'audio/mp4; codecs="mp4a.40.2"',
                          },
                        },
                      ],
                    },
                  },
                ],
              },
            ),
          );

        final searchRepo = SearchSourceImpl(
          soundcloudTrackSource: scSource,
          youtubeTrackSource: _StubYoutubeSource(),
          dio: searchDio,
          retryPolicy: RetryPolicy(delay: (_) async {}),
        );

        final userResults = await searchRepo.searchExternal(
          'Frank Ocean Nights',
        );
        expect(userResults, hasLength(1));
        expect(userResults.single.id, '342393206');
        expect(userResults.single.artist, 'Frank Ocean');
        expect(userResults.single.album, 'Blonde');

        final freeOnly = await searchRepo.searchSoundCloud(
          'Frank Ocean Nights',
          onlyFullStream: true,
        );
        expect(freeOnly, isEmpty);
      },
    );

    test(
      'YoutubeTrackSource prefers progressive muxed MP4 (itag=18) with lossless audio extraction over 1 MB 403-gated adaptive audioOnly in download and directStream',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        const channel = MethodChannel('plugins.flutter.io/path_provider');
        final docs = await Directory.systemTemp.createTemp('yt_muxed_test_');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (_) async => docs.path);
        addTearDown(() async {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null);
          await docs.delete(recursive: true);
        });

        final muxedUrl = Uri.parse(
          'https://rr1.googlevideo.com/videoplayback?itag=18&c=ANDROID',
        );
        final adaptiveUrl = Uri.parse(
          'https://rr1.googlevideo.com/videoplayback?itag=140&c=ANDROID',
        );
        final manifest = StreamManifest([
          _FakeMuxedStreamInfo(
            tag: 18,
            url: muxedUrl,
            container: StreamContainer.mp4,
            size: const FileSize(8),
            bitrate: const Bitrate(360000),
          ),
          AudioOnlyStreamInfo(
            VideoId('r4l9bFqgMaQ'),
            140,
            adaptiveUrl,
            StreamContainer.mp4,
            const FileSize(8),
            const Bitrate(128000),
            'mp4a.40.2',
            'medium',
            const [],
            MediaType('audio', 'mp4'),
            null,
          ),
        ]);

        final requestedUrls = <Uri>[];
        final streamDio = Dio();
        streamDio.interceptors.add(
          InterceptorsWrapper(
            onRequest: (options, handler) {
              requestedUrls.add(options.uri);
              if (options.uri.queryParameters['itag'] == '140') {
                // Simulates YouTube's PO-token 403 wall on adaptive audioOnly!
                handler.reject(
                  DioException.badResponse(
                    statusCode: 403,
                    requestOptions: options,
                    response: Response(
                      requestOptions: options,
                      statusCode: 403,
                    ),
                  ),
                );
                return;
              }
              handler.resolve(
                Response<ResponseBody>(
                  requestOptions: options,
                  statusCode: 206,
                  data: ResponseBody.fromBytes(const [
                    0x66,
                    0x74,
                    0x79,
                    0x70,
                    1,
                    2,
                    3,
                    4,
                  ], 206),
                ),
              );
            },
          ),
        );

        final ffmpegCalls = <List<String>>[];
        final yt = _StaticManifestYoutube(manifest);
        final source = YoutubeTrackSource(
          youtube: yt,
          streamDio: streamDio,
          ffmpegRunner: (args, _) async {
            ffmpegCalls.add(args);
            final outPath = args.last;
            await File(outPath).writeAsBytes(const [0xAA, 0xBB, 0xCC, 0xDD]);
            return true;
          },
        );

        // 1) directStream selects progressive muxed MP4 (itag=18) with requireWatchPage: false.
        final direct = await source.directStream('r4l9bFqgMaQ');
        expect(direct, isNotNull);
        expect(direct!.url, muxedUrl);
        expect(yt.lastRequireWatchPage, isFalse);

        // 2) download fetches muxed MP4 without hitting the 403 adaptive stream
        //    and extracts pure audio with `-c:a copy`.
        const preview = TrackPreview(
          id: 'r4l9bFqgMaQ',
          title: 'Nights',
          artist: 'Frank Ocean',
          source: SourceType.youtube,
          originalUrl: 'https://www.youtube.com/watch?v=r4l9bFqgMaQ',
          urlFile: '',
        );
        final fileName = await source.download(preview);
        expect(requestedUrls, [muxedUrl]);
        expect(ffmpegCalls, hasLength(1));
        expect(ffmpegCalls.single, containsAllInOrder(['-vn', '-c:a', 'copy']));
        expect(await File('${docs.path}/$fileName').readAsBytes(), const [
          0xAA,
          0xBB,
          0xCC,
          0xDD,
        ]);
      },
    );
  });
}

class _FakeMuxedStreamInfo extends Fake implements MuxedStreamInfo {
  _FakeMuxedStreamInfo({
    required this.tag,
    required this.url,
    required this.container,
    required this.size,
    required this.bitrate,
  });

  @override
  final int tag;

  @override
  final Uri url;

  @override
  final StreamContainer container;

  @override
  final FileSize size;

  @override
  final Bitrate bitrate;

  @override
  Null get audioTrack => null;

  @override
  bool get isThrottled => false;
}

class _StaticManifestYoutube extends Fake implements YoutubeExplode {
  _StaticManifestYoutube(this.manifest);

  final StreamManifest manifest;
  bool? lastRequireWatchPage;

  @override
  VideoClient get videos => _StaticManifestVideos(this);
}

class _StaticManifestVideos extends Fake implements VideoClient {
  _StaticManifestVideos(this.owner);
  final _StaticManifestYoutube owner;

  @override
  StreamClient get streams => _StaticManifestStreams(owner);
}

class _StaticManifestStreams extends Fake implements StreamClient {
  _StaticManifestStreams(this.owner);
  final _StaticManifestYoutube owner;

  @override
  Future<StreamManifest> getManifest(
    dynamic videoId, {
    bool fullManifest = false,
    List<YoutubeApiClient>? ytClients,
    bool requireWatchPage = true,
  }) async {
    owner.lastRequireWatchPage = requireWatchPage;
    return owner.manifest;
  }
}

class _FakeDownloadableSoundcloud extends Fake implements TrackSource {
  _FakeDownloadableSoundcloud(this.downloadedIds);
  final List<String> downloadedIds;

  @override
  SourceType get sourceType => SourceType.soundcloud;

  @override
  bool canHandle(String input) => input.contains('soundcloud.com');

  @override
  Future<String> download(
    TrackPreview track, {
    OperationCancellation? cancellation,
  }) async {
    downloadedIds.add(track.id);
    return 'sc_${track.id}.mp3';
  }
}
