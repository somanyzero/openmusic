import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/layers/data/repositories/remote_album_lookup_repository.dart';
import 'package:owlsonic/layers/data/repositories/remote_artist_catalog_repository.dart';
import 'package:owlsonic/layers/domain/entities/artist.dart';
import 'package:owlsonic/layers/domain/entities/artist_catalog_details.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/repositories/album_lookup_repository.dart';
import 'package:owlsonic/layers/domain/repositories/artist_catalog_repository.dart';
import 'package:owlsonic/layers/domain/repositories/search_source.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:owlsonic/layers/presentation/features/album/bloc/album_cubit.dart';
import 'package:owlsonic/layers/presentation/features/artist_catalog/bloc/artist_catalog_cubit.dart';

class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter(this._handler);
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

class _FakeTrackRepository implements TrackRepository {
  _FakeTrackRepository(this._tracks);
  final List<Track> _tracks;

  @override
  Future<List<Track>> getTracks() async => _tracks;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeSearchSource implements SearchSource {
  final List<String> queries = [];

  @override
  Future<List<TrackPreview>> searchExternal(
    String query, {
    int offset = 0,
  }) async {
    queries.add(query);
    return const [
      TrackPreview(
        id: 'yt-black-skinhead',
        title: 'Kanye West - Black Skinhead',
        artist: 'Kanye West',
        duration: Duration(seconds: 188),
        source: SourceType.youtube,
        originalUrl: 'https://youtube.com/watch?v=yt-black-skinhead',
        urlFile: '',
      ),
    ];
  }

  @override
  Future<List<TrackPreview>> searchFastTrack(String query) =>
      searchExternal(query);
}

ResponseBody _json(Object data) => ResponseBody.fromString(
  jsonEncode(data),
  200,
  headers: {
    Headers.contentTypeHeader: ['application/json'],
  },
);

void main() {
  test(
    'RemoteAlbumLookupRepository rejects tribute/karaoke/wrong-artist hits and resolves exact studio album',
    () async {
      final ivySeed = Track(
        id: '01a224b5-ivy',
        title: 'Ivy',
        artists: const [Artist(id: 'blonded', name: 'blonded')],
        album: null,
        filePath: 'ivy.m4a',
        duration: const Duration(milliseconds: 249220),
        addedAt: DateTime.utc(2026, 11, 29),
        source: const Source(
          type: SourceType.owlsonic,
          originalUrl: 'owlsonic:track/01a224b5-ivy',
        ),
      );

      final dio = Dio()
        ..httpClientAdapter = _FakeAdapter((options) {
          final host = options.uri.host;
          final path = options.uri.path;

          // iTunes returns a trap tribute hit (`Blond Piano`) FIRST!
          if (host == 'itunes.apple.com' && path == '/search') {
            return _json({
              'resultCount': 2,
              'results': [
                {
                  'wrapperType': 'track',
                  'kind': 'song',
                  'collectionId': 999999,
                  'collectionName': 'Piano Tribute to Frank Ocean',
                  'trackName': 'Ivy',
                  'artistName': 'Blond Piano',
                  'trackCount': 12,
                  'trackTimeMillis': 245089,
                  'artworkUrl100': 'https://example.com/trap100x100bb.jpg',
                },
                {
                  'wrapperType': 'track',
                  'kind': 'song',
                  'collectionId': 1146195596,
                  'collectionName': 'Blonde',
                  'trackName': 'White Ferrari',
                  'artistName': 'Frank Ocean',
                  'trackCount': 17,
                  'trackTimeMillis': 248808,
                  'artworkUrl100': 'https://example.com/blonde100x100bb.jpg',
                },
              ],
            });
          }

          // Deezer returns karaoke trap AND real Frank Ocean `Blonde` (`id = 777`)!
          if (host == 'api.deezer.com' && path == '/search') {
            return _json({
              'data': [
                {
                  'id': 1,
                  'title': 'Ivy (Karaoke Version)',
                  'duration': 249,
                  'artist': {'id': 50, 'name': 'ZZang KARAOKE'},
                  'album': {'id': 555, 'title': 'Karaoke Vol. 1'},
                },
                {
                  'id': 2,
                  'title': 'Ivy',
                  'duration': 249,
                  'artist': {'id': 4050205, 'name': 'Frank Ocean'},
                  'album': {
                    'id': 777,
                    'title': 'Blonde',
                    'cover_xl': 'https://example.com/blonde_xl.jpg',
                  },
                },
              ],
            });
          }

          if (host == 'api.deezer.com' && path == '/album/777') {
            return _json({
              'id': 777,
              'title': 'Blonde',
              'release_date': '2016-08-20',
              'cover_xl': 'https://example.com/blonde_xl.jpg',
              'artist': {'id': 4050205, 'name': 'Frank Ocean'},
              'tracks': {
                'data': [
                  {
                    'id': 201,
                    'title': 'Nikes',
                    'duration': 314,
                    'artist': {'name': 'Frank Ocean'},
                  },
                  {
                    'id': 202,
                    'title': 'Ivy',
                    'duration': 249,
                    'artist': {'name': 'Frank Ocean'},
                  },
                ],
              },
            });
          }

          return _json({'results': [], 'data': []});
        });

      final AlbumLookupRepository repo = RemoteAlbumLookupRepository(
        tracks: _FakeTrackRepository([ivySeed]),
        dio: dio,
      );

      final cubit = AlbumCubit(
        lookup: repo,
        seedTrack: ivySeed,
        searchSource: _FakeSearchSource(),
      );
      await cubit.load();

      expect(cubit.state.status, AlbumLoadStatus.ready);
      final album = cubit.state.album!;
      expect(album.title, 'Blonde');
      expect(album.artist, 'Frank Ocean');
      expect(album.releaseYear, 2016);
      expect(album.tracks, hasLength(2));
      expect(album.tracks[1].title, 'Ivy');
      expect(album.tracks[1].isInLibrary, isTrue);

      await cubit.close();
    },
  );

  test(
    'RemoteArtistCatalogRepository anchors ROCKET via plain search when structured Deezer query misses and ignores homonym rock band',
    () async {
      final rocketSeed = Track(
        id: '01a224b5-rocket-aaa',
        title: 'A A A (feat. LILDRUGHILL)',
        artists: const [Artist(id: 'rocket', name: 'ROCKET')],
        duration: const Duration(milliseconds: 173162),
        addedAt: DateTime.utc(2026, 11, 29),
        source: const Source(
          type: SourceType.owlsonic,
          originalUrl: 'owlsonic:track/01a224b5-rocket-aaa',
        ),
      );

      final dio = Dio()
        ..httpClientAdapter = _FakeAdapter((options) {
          final path = options.uri.path;
          final q = options.uri.queryParameters['q'] ?? '';
          if (path == '/search/artist') {
            // Homonym trap: American indie rock band `Rocket` is #1!
            return _json({
              'data': [
                {'id': 323623071, 'name': 'Rocket', 'nb_fan': 642},
                {'id': 13579, 'name': 'Rocket', 'nb_fan': 1106},
              ],
            });
          }
          if (path == '/search') {
            if (q.contains('artist:')) {
              // Structured Deezer query drops 1-letter words `"A A A"`!
              return _json({
                'data': [
                  {
                    'id': 1144863,
                    'title': 'Rocket Man',
                    'duration': 281,
                    'artist': {'id': 413, 'name': 'Elton John'},
                    'album': {'id': 99, 'title': 'Diamonds'},
                  },
                ],
              });
            }
            return _json({
              'data': [
                {
                  'id': 9001,
                  'title': 'A A A',
                  'duration': 173,
                  'artist': {
                    'id': 13579,
                    'name': 'Rocket',
                    'picture_xl': 'https://example.com/rocket_xl.jpg',
                  },
                  'album': {'id': 3001, 'title': 'Aeon Values'},
                },
              ],
            });
          }
          if (path == '/artist/13579/top') {
            return _json({
              'data': [
                {
                  'id': 9001,
                  'title': 'A A A',
                  'duration': 173,
                  'artist': {'name': 'Rocket'},
                },
                {
                  'id': 9002,
                  'title': 'Инкассатор',
                  'duration': 152,
                  'artist': {'name': 'Rocket'},
                },
              ],
            });
          }
          if (path == '/artist/13579/albums') {
            return _json({
              'data': [
                {
                  'id': 3001,
                  'title': 'Aeon Values',
                  'record_type': 'album',
                  'release_date': '2021-07-09',
                  'cover_xl': 'https://example.com/aeon_xl.jpg',
                },
                {
                  'id': 3002,
                  'title': 'CSO',
                  'record_type': 'ep',
                  'release_date': '2020-05-01',
                  'cover_xl': 'https://example.com/cso_xl.jpg',
                },
              ],
            });
          }
          return _json({'results': [], 'data': []});
        });

      final ArtistCatalogRepository repo = RemoteArtistCatalogRepository(
        tracks: _FakeTrackRepository([rocketSeed]),
        dio: dio,
      );

      final cubit = ArtistCatalogCubit(
        lookup: repo,
        artistName: 'ROCKET',
        seedTrack: rocketSeed,
      );
      await cubit.load();

      expect(cubit.state.status, ArtistCatalogLoadStatus.ready);
      final artist = cubit.state.artist!;
      expect(artist.id, 'deezer:13579');
      expect(artist.name, 'ROCKET');
      expect(artist.imageUrl, 'https://example.com/rocket_xl.jpg');
      expect(artist.popularTracks, hasLength(2));
      expect(artist.popularTracks[0].title, 'A A A');
      expect(artist.popularTracks[0].isInLibrary, isTrue);
      expect(artist.popularTracks[1].title, 'Инкассатор');
      expect(artist.albums, hasLength(2));
      expect(artist.albums.first, isA<ArtistAlbumSummary>());
      expect(artist.albums.first.title, 'Aeon Values');
      expect(artist.libraryTracks.single.id, rocketSeed.id);

      await cubit.close();
    },
  );

  test(
    'RemoteArtistCatalogRepository does NOT override iTunes-anchored Russian BATO with German homonym BATO on Deezer',
    () async {
      final batoSeed = Track(
        id: '01a224bb-bato-k',
        title: 'K',
        artists: const [Artist(id: 'bato', name: 'BATO - Topic')],
        duration: const Duration(milliseconds: 128012),
        addedAt: DateTime.utc(2026, 11, 29),
        source: const Source(
          type: SourceType.owlsonic,
          originalUrl: 'owlsonic:track/01a224bb-bato-k',
        ),
      );

      final dio = Dio()
        ..httpClientAdapter = _FakeAdapter((options) {
          final host = options.uri.host;
          final path = options.uri.path;
          if (host == 'api.deezer.com' && path == '/search/artist') {
            // Homonym trap: German rapper BATO (`4939464`)!
            return _json({
              'data': [
                {'id': 4939464, 'name': 'BATO', 'nb_fan': 1485},
              ],
            });
          }
          if (host == 'api.deezer.com' && path == '/artist/4939464/top') {
            return _json({
              'data': [
                {
                  'id': 446673062,
                  'title': 'Deine Augen',
                  'duration': 180,
                  'artist': {'name': 'BATO'},
                },
              ],
            });
          }
          if (host == 'itunes.apple.com' && path == '/search') {
            return _json({
              'results': [
                {
                  'wrapperType': 'track',
                  'kind': 'song',
                  'artistId': 1473810401,
                  'artistName': 'BATO',
                  'trackId': 55001,
                  'trackName': 'K',
                  'collectionName': '6lankname 2',
                  'trackTimeMillis': 128000,
                },
              ],
            });
          }
          if (host == 'itunes.apple.com' && path == '/lookup') {
            final entity = options.uri.queryParameters['entity'];
            if (entity == 'song') {
              return _json({
                'results': [
                  {
                    'wrapperType': 'artist',
                    'artistId': 1473810401,
                    'artistName': 'BATO',
                    'primaryGenreName': 'Хип-хоп',
                  },
                  {
                    'wrapperType': 'track',
                    'kind': 'song',
                    'trackId': 55001,
                    'trackName': 'K',
                    'artistName': 'BATO',
                    'trackTimeMillis': 128000,
                  },
                ],
              });
            }
            if (entity == 'album') {
              return _json({
                'results': [
                  {
                    'wrapperType': 'collection',
                    'collectionId': 88001,
                    'artistId': 1473810401,
                    'artistName': 'BATO',
                    'collectionName': '6lankname 2',
                    'trackCount': 12,
                    'releaseDate': '2024-03-15T00:00:00Z',
                    'artworkUrl100': 'https://example.com/6lank100x100bb.jpg',
                  },
                  {
                    'wrapperType': 'collection',
                    'collectionId': 88099,
                    'artistId': 999999,
                    'artistName': 'Other Artist',
                    'collectionName':
                        'Random Guest Track (feat. BATO) - Single',
                    'trackCount': 1,
                    'releaseDate': '2024-01-01T00:00:00Z',
                  },
                ],
              });
            }
          }
          return _json({'results': [], 'data': []});
        });

      final repo = RemoteArtistCatalogRepository(
        tracks: _FakeTrackRepository([batoSeed]),
        dio: dio,
      );
      final details = await repo.resolveArtist(
        artistName: 'BATO - Topic',
        seedTrack: batoSeed,
      );

      expect(details, isNotNull);
      expect(details!.id, 'itunes:1473810401');
      expect(details.name, 'BATO');
      expect(details.popularTracks.single.title, 'K');
      expect(details.albums.map((a) => a.title).toList(), ['6lankname 2']);
    },
  );

  test(
    'RemoteArtistCatalogRepository resolves SoundCloud @aquagwap upload to AQUAKEY using sibling library track anchor',
    () async {
      final scUpload = Track(
        id: 'sc-alone',
        title: 'AQUAKEY - ALONE (glorykeyz & aquagwap)',
        artists: const [Artist(id: '@aquagwap', name: '@aquagwap')],
        duration: const Duration(milliseconds: 128349),
        addedAt: DateTime.utc(2026, 11, 29),
        source: const Source(
          type: SourceType.owlsonic,
          originalUrl: 'owlsonic:track/sc-alone',
        ),
      );
      final siblingTrack = Track(
        id: 'lib-no-trust',
        title: 'No Trust',
        artists: const [Artist(id: 'aquakey', name: 'Aquakey')],
        duration: const Duration(milliseconds: 183323),
        addedAt: DateTime.utc(2026, 11, 29),
        source: const Source(
          type: SourceType.owlsonic,
          originalUrl: 'owlsonic:track/lib-no-trust',
        ),
      );

      final dio = Dio()
        ..httpClientAdapter = _FakeAdapter((options) {
          final path = options.uri.path;
          final q = options.uri.queryParameters['q'] ?? '';
          if (path == '/search' && q.contains('No Trust')) {
            return _json({
              'data': [
                {
                  'id': 2439680245,
                  'title': 'No Trust',
                  'duration': 183,
                  'artist': {
                    'id': 72951672,
                    'name': 'AQUAKEY',
                    'picture_xl': 'https://example.com/aquakey_xl.jpg',
                  },
                  'album': {'id': 484052415, 'title': 'g33k glam, Vol. 2'},
                },
              ],
            });
          }
          if (path == '/artist/72951672/top') {
            return _json({
              'data': [
                {
                  'id': 2941342641,
                  'title': 'Eternity',
                  'duration': 140,
                  'artist': {'name': 'AQUAKEY'},
                },
              ],
            });
          }
          if (path == '/artist/72951672/albums') {
            return _json({
              'data': [
                {
                  'id': 858325502,
                  'title': 'Духлесс3',
                  'record_type': 'album',
                  'release_date': '2025-01-10',
                  'cover_xl': 'https://example.com/duhless3.jpg',
                },
              ],
            });
          }
          return _json({'results': [], 'data': []});
        });

      final repo = RemoteArtistCatalogRepository(
        tracks: _FakeTrackRepository([scUpload, siblingTrack]),
        dio: dio,
      );
      final details = await repo.resolveArtist(
        artistName: '@aquagwap',
        seedTrack: scUpload,
      );

      expect(details, isNotNull);
      expect(details!.id, 'deezer:72951672');
      expect(details.name, 'AQUAKEY');
      expect(details.albums.single.title, 'Духлесс3');
      expect(details.libraryTracks, hasLength(2));
    },
  );
}
