import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic_catalog_repository.dart';
import 'package:owlsonic/layers/domain/entities/catalog/catalog_models.dart';
import 'package:owlsonic/layers/domain/repositories/catalog_repository.dart';

import 'support/catalog_fixtures.dart';
import 'support/fake_owlsonic_backend.dart';

void main() {
  late FakeCloud cloud;
  late OwlSonicCatalogRepository repository;

  setUp(() {
    cloud = FakeCloud(initialTokens: tokens());
    repository = OwlSonicCatalogRepository(client: cloud.client);
  });

  void reply(String route, Object? body, [int status = 200]) =>
      cloud.backend.on(route, (_) => FakeReply(status, body));

  Future<CatalogFailureKind> failureOf(Future<Object?> call) async {
    try {
      await call;
    } on CatalogException catch (e) {
      return e.kind;
    }
    fail('expected CatalogException');
  }

  group('real backend responses', () {
    test('track search: identity, artists, album, version, sources', () async {
      reply('GET /v1/search', catalogFixture('search_tracks_page1'));
      final page = await repository.search(query: 'daft');

      expect(page.items, hasLength(2));
      final track = page.items[0] as CatalogTrack;
      expect(track.id, '0192f1a0-0000-7000-8000-000000000001');
      expect(track.title, 'One More Time');
      expect(track.artists.single.name, 'Daft Punk');
      expect(track.artists.single.id, isNotEmpty);
      expect(track.album!.title, 'Discovery');
      expect(track.durationMs, 320000);
      expect(track.version.kind, 'original');
      expect(track.version.displayLabel, isNull);
      final source = track.sources.single;
      expect(source.provider, 'musicbrainz');
      expect(source.providerTrackId, isNot(track.id));
      expect(source.availability, 'not_supported');
      expect(source.capabilities.playback, isFalse);
      expect(source.capabilities.metadata, isTrue);
      expect(source.url, startsWith('https://musicbrainz.org/'));
      expect(track.isrc, isNull);

      // nullable album / duration, non-original version
      final second = page.items[1] as CatalogTrack;
      expect(second.album, isNull);
      expect(second.durationMs, isNull);
      expect(second.version.displayLabel, 'Live 2007');

      expect(page.hasMore, isTrue);
      expect(page.nextCursor, isNotEmpty);
      expect(page.providerStatus.single.status, 'ok');
    });

    test('artist and album search', () async {
      reply('GET /v1/search', catalogFixture('search_artists'));
      final artists = (await repository.search(
        query: 'daft',
        type: CatalogSearchType.artist,
      )).items.cast<CatalogArtist>();
      expect(artists[0].name, 'Daft Punk');
      expect(artists[0].disambiguation, 'French electronic duo');
      expect(artists[1].disambiguation, isNull);

      reply('GET /v1/search', catalogFixture('search_albums'));
      final albums = (await repository.search(
        query: 'disc',
        type: CatalogSearchType.album,
      )).items.cast<CatalogAlbum>();
      expect(albums[0].title, 'Discovery');
      expect(albums[0].artistByline, 'Daft Punk');
      expect(albums[0].albumType, 'Album');
      expect(albums[1].artistByline, isNull);
    });

    test('track detail has no `type` and carries isrc / aliases', () async {
      reply('GET /v1/catalog/tracks/t1', catalogFixture('track_detail'));
      final track = await repository.track('t1');
      expect(track.title, 'One More Time');
      expect(track.isrc, 'FRZ110001234');
      expect(track.aliases, ['One More Time (radio edit)']);
      expect(track.sources.single.provider, 'musicbrainz');
      expect(track.canPlay, isFalse);
    });

    test('providers', () async {
      reply('GET /v1/catalog/providers', catalogFixture('providers'));
      final providers = await repository.providers();
      expect(providers.single.id, 'musicbrainz');
      expect(providers.single.displayName, 'MusicBrainz');
      expect(providers.single.enabled, isTrue);
      expect(providers.single.live, isFalse);
      expect(providers.single.capabilities.playback, isFalse);
    });

    test('empty results and a degraded provider', () async {
      reply('GET /v1/search', catalogFixture('search_empty'));
      final empty = await repository.search(query: 'zz');
      expect(empty.items, isEmpty);
      expect(empty.degradedProviders, isEmpty, reason: 'disabled ≠ failure');

      reply('GET /v1/search', catalogFixture('search_provider_degraded'));
      final degraded = await repository.search(query: 'zz');
      expect(degraded.degradedProviders.single.status, 'timeout');
    });

    test('later pages report skipped, which is not a failure', () async {
      reply('GET /v1/search', catalogFixture('search_tracks_page2'));
      final page = await repository.search(query: 'daft', cursor: 'c');
      expect(page.providerStatus.single.status, 'skipped');
      expect(page.degradedProviders, isEmpty);
      expect(page.hasMore, isFalse);
      expect(page.nextCursor, isNull);
    });

    test(
      'every backend failure status except ok/skipped/disabled degrades',
      () {
        for (final status in [
          'rate_limited',
          'timeout',
          'unavailable',
          'invalid_response',
        ]) {
          expect(
            CatalogProviderStatus(provider: 'p', status: status).isDegraded,
            isTrue,
            reason: status,
          );
        }
        for (final status in ['ok', 'skipped', 'disabled']) {
          expect(
            CatalogProviderStatus(provider: 'p', status: status).isDegraded,
            isFalse,
            reason: status,
          );
        }
      },
    );
  });

  group('requests', () {
    test('send q, type, limit and cursor; omit an absent cursor', () async {
      reply('GET /v1/search', catalogFixture('search_tracks_page1'));
      await repository.search(
        query: 'daft punk',
        type: CatalogSearchType.album,
        limit: 10,
      );
      await repository.search(query: 'daft punk', limit: 10, cursor: 'c2');

      final calls = cloud.backend.to('GET /v1/search');
      expect(calls[0].query, {'q': 'daft punk', 'type': 'album', 'limit': 10});
      expect(calls[1].query, {
        'q': 'daft punk',
        'type': 'track',
        'limit': 10,
        'cursor': 'c2',
      });
      expect(calls[0].bearer, 'access-1');
    });

    test('cursor pagination walks pages with the backend cursor', () async {
      cloud.backend.on(
        'GET /v1/search',
        (r) => FakeReply(
          200,
          r.query['cursor'] == null
              ? catalogFixture('search_tracks_page1')
              : catalogFixture('search_tracks_page2'),
        ),
      );
      final first = await repository.search(query: 'daft');
      final second = await repository.search(
        query: 'daft',
        cursor: first.nextCursor,
      );
      expect(second.items.single.id, endsWith('0003'));
      expect(second.hasMore, isFalse);
      expect(
        cloud.backend.to('GET /v1/search').last.query['cursor'],
        first.nextCursor,
      );
    });

    test('unknown ids are percent-encoded into the path', () async {
      reply('GET /v1/catalog/tracks/a%2Fb', catalogFixture('track_detail'));
      await repository.track('a/b');
      expect(cloud.backend.requests.single.path, '/v1/catalog/tracks/a%2Fb');
    });
  });

  group('invalid responses are rejected, not defaulted', () {
    Future<void> rejects(
      Map<String, dynamic> Function(Map<String, dynamic>) mutate, {
      String fixture = 'search_tracks_page1',
    }) async {
      final body = mutate(catalogFixture(fixture));
      reply('GET /v1/search', body);
      expect(
        await failureOf(repository.search(query: 'daft')),
        CatalogFailureKind.server,
        reason: '$body',
      );
    }

    Map<String, dynamic> firstItem(Map<String, dynamic> page) =>
        (page['items'] as List).first as Map<String, dynamic>;

    test('missing top-level keys', () async {
      for (final key in [
        'items',
        'next_cursor',
        'has_more',
        'provider_status',
      ]) {
        await rejects((j) => j..remove(key));
      }
    });

    test('has_more without a cursor', () async {
      await rejects((j) => j..['next_cursor'] = null);
    });

    test('track fields: title, artists, version, sources, album key', () async {
      await rejects((j) => j..['items'] = [firstItem(j)..remove('title')]);
      await rejects((j) => j..['items'] = [firstItem(j)..remove('artists')]);
      await rejects((j) => j..['items'] = [firstItem(j)..remove('version')]);
      await rejects((j) => j..['items'] = [firstItem(j)..remove('sources')]);
      await rejects((j) => j..['items'] = [firstItem(j)..remove('album')]);
      await rejects(
        (j) => j..['items'] = [firstItem(j)..['duration_ms'] = '3:20'],
      );
    });

    test('artist ref and source details', () async {
      await rejects(
        (j) => j
          ..['items'] = [
            firstItem(j)..['artists'] = ['Daft Punk'],
          ],
      );
      await rejects(
        (j) => j
          ..['items'] = [
            firstItem(j)
              ..['sources'] = [
                {'provider': 'musicbrainz'},
              ],
          ],
      );
      await rejects(
        (j) => j
          ..['items'] = [
            firstItem(j)
              ..['sources'] = [
                {
                  ...(firstItem(j)['sources'] as List).first as Map,
                  'capabilities': ['metadata'],
                },
              ],
          ],
      );
    });

    test('detail without required fields', () async {
      final detail = catalogFixture('track_detail')..remove('aliases');
      reply('GET /v1/catalog/tracks/t1', detail);
      expect(
        await failureOf(repository.track('t1')),
        CatalogFailureKind.server,
      );
    });

    test('non-object body', () async {
      reply('GET /v1/search', ['nope']);
      expect(
        await failureOf(repository.search(query: 'daft')),
        CatalogFailureKind.server,
      );
    });

    test('unknown extra keys and unknown item types are tolerated', () async {
      final body = catalogFixture('search_tracks_page1');
      (body['items'] as List)
        ..add({'type': 'playlist', 'id': 'x', 'whatever': 1})
        ..first['new_field'] = 42;
      body['extra'] = true;
      reply('GET /v1/search', body);
      expect((await repository.search(query: 'daft')).items, hasLength(2));
    });
  });

  group('errors', () {
    test('signed out: account required, no request sent', () async {
      final signedOut = FakeCloud();
      final repo = OwlSonicCatalogRepository(client: signedOut.client);
      expect(
        await failureOf(repo.search(query: 'daft')),
        CatalogFailureKind.accountRequired,
      );
      expect(signedOut.backend.requests, isEmpty);
    });

    test('401 that cannot refresh: account required', () async {
      cloud.backend.on(
        'GET /v1/search',
        (_) => FakeReply.error(401, 'UNAUTHORIZED'),
      );
      cloud.backend.on(
        'POST /v1/auth/refresh',
        (_) => FakeReply.error(401, 'UNAUTHORIZED'),
      );
      expect(
        await failureOf(repository.search(query: 'daft')),
        CatalogFailureKind.accountRequired,
      );
    });

    test('expired token is refreshed once and the search succeeds', () async {
      var first = true;
      cloud.backend.on('GET /v1/search', (r) {
        if (first) {
          first = false;
          return FakeReply.error(401, 'UNAUTHORIZED');
        }
        return FakeReply(200, catalogFixture('search_empty'));
      });
      reply('POST /v1/auth/refresh', credentials());
      final page = await repository.search(query: 'daft');
      expect(page.items, isEmpty);
      expect(cloud.backend.to('GET /v1/search').last.bearer, 'access-2');
    });

    test('catalog disabled (generic NOT_FOUND) is unavailable', () async {
      reply('GET /v1/search', catalogFixture('error_route_not_found'), 404);
      expect(
        await failureOf(repository.search(query: 'daft')),
        CatalogFailureKind.unavailable,
      );
      reply(
        'GET /v1/catalog/tracks/t1',
        catalogFixture('error_route_not_found'),
        404,
      );
      expect(
        await failureOf(repository.track('t1')),
        CatalogFailureKind.unavailable,
      );
    });

    test('CATALOG_TRACK_NOT_FOUND is not "catalog disabled"', () async {
      reply(
        'GET /v1/catalog/tracks/t1',
        catalogFixture('error_catalog_track_not_found'),
        404,
      );
      expect(
        await failureOf(repository.track('t1')),
        CatalogFailureKind.trackNotFound,
      );
    });

    test('INVALID_SEARCH_CURSOR', () async {
      reply('GET /v1/search', catalogFixture('error_invalid_cursor'), 400);
      expect(
        await failureOf(repository.search(query: 'daft', cursor: 'garbage')),
        CatalogFailureKind.invalidCursor,
      );
    });

    test('429 is rate limited', () async {
      cloud.backend.on(
        'GET /v1/search',
        (_) => FakeReply.error(429, 'RATE_LIMITED', retryable: true),
      );
      expect(
        await failureOf(repository.search(query: 'daft')),
        CatalogFailureKind.rateLimited,
      );
    });

    test('offline and 500 map to offline / server', () async {
      cloud.backend.offline = true;
      expect(
        await failureOf(repository.search(query: 'daft')),
        CatalogFailureKind.offline,
      );
      cloud.backend.offline = false;
      cloud.backend.on(
        'GET /v1/search',
        (_) => FakeReply.error(500, 'INTERNAL'),
      );
      expect(
        await failureOf(repository.search(query: 'daft')),
        CatalogFailureKind.server,
      );
    });
  });
}
