import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/network/owlsonic/client_capabilities.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';

import 'support/fake_owlsonic_backend.dart';
import 'support/openapi_validator.dart';

const _id1 = '018f2c3a-0000-7000-8000-000000000001';
const _id2 = '018f2c3a-0000-7000-8000-000000000002';
const _id3 = '018f2c3a-0000-7000-8000-000000000003';
const _time = '2026-10-23T10:00:00Z';

/// The handoff fixtures normalise ids, times and cursors to placeholders
/// (`<uuid-1>`, `<timestamp>`, `<cursor>`); they are replaced by valid values
/// so the client decoders can run on them. The shape is untouched.
Object fixture(String name) {
  final text = File('test/contract/fixtures/$name.json')
      .readAsStringSync()
      .replaceAllMapped(
        RegExp(r'<uuid-(\d+)>'),
        (m) => '018f2c3a-0000-7000-8000-${m[1]!.padLeft(12, '0')}',
      )
      .replaceAll('<timestamp>', _time)
      .replaceAll('<cursor>', 'cursor-1');
  return jsonDecode(text) as Object;
}

void main() {
  final contract = OpenApiContract.load('docs/contract/openapi.2.0.json');
  late FakeCloud cloud;
  late OwlSonic2Api api;

  /// A response body must itself be valid against the contract before the
  /// client is asked to decode it.
  FakeReply ok(String schema, Object body, [int status = 200]) {
    expect(contract.validate(schema, body), isEmpty, reason: 'fixture $schema');
    return FakeReply(status, body);
  }

  void bodyIsValid(String route, String schema) {
    final request = cloud.backend.to(route).single;
    expect(
      contract.validate(schema, request.body),
      isEmpty,
      reason: 'request body of $route',
    );
  }

  setUp(() async {
    cloud = FakeCloud(initialTokens: tokens());
    await cloud.session.restore();
    api = OwlSonic2Api(cloud.client);
  });

  group('capabilities', () {
    test('decodes the handoff fixture', () async {
      final raw = fixture('capabilities') as Map<String, dynamic>;
      cloud.backend.on(
        'GET /v1/capabilities',
        (_) => ok('CapabilitiesResponse', raw),
      );
      final caps = await api.capabilities();
      final features = raw['api_features'] as Map<String, dynamic>;
      expect(caps.home, features['home']);
      expect(caps.unifiedLibrary, features['unified_library']);
      expect(caps.sharedPlayback, features['shared_playback']);
      expect(caps.sharedIngestion, features['shared_ingestion']);
      expect(caps.waveCandidates, features['wave_candidates']);
      expect(caps.syncCapabilities, {'sync-ext.v1'});
      expect(
        caps.limits!.streamUrlTtlSeconds,
        (raw['limits'] as Map)['stream_url_ttl_seconds'],
      );
      expect(caps.consentVersionRequired, isA<int>());
    });

    test('404 means every 2.0 feature is off', () async {
      cloud.backend.on(
        'GET /v1/capabilities',
        (_) => FakeReply.error(404, 'NOT_FOUND'),
      );
      final caps = await api.capabilities();
      expect(caps, const ServerCapabilities.off());
      expect(caps.anyEnabled, isFalse);
    });

    test('other errors are not mistaken for "off"', () async {
      cloud.backend.on(
        'GET /v1/capabilities',
        (_) => FakeReply.error(503, 'SERVICE_UNAVAILABLE', retryable: true),
      );
      await expectLater(
        api.capabilities(),
        throwsA(isA<OwlSonicApiException>()),
      );
    });

    test('a malformed answer is an invalid_response', () async {
      cloud.backend.on(
        'GET /v1/capabilities',
        (_) => const FakeReply(200, {'api_features': {}}),
      );
      await expectLater(
        api.capabilities(),
        throwsA(
          isA<OwlSonicApiException>().having(
            (e) => e.kind,
            'kind',
            OwlSonicApiErrorKind.invalidResponse,
          ),
        ),
      );
    });
  });

  group('resolve', () {
    Map<String, Object?> available() => {
      'status': 'AVAILABLE',
      'asset_id': _id1,
      'stream': {
        'url': 'https://s3.example.com/audio/x.m4a?sig=abc',
        'expires_at': '2026-10-23T10:15:00Z',
        'expires_in': 900,
        'accept_ranges': true,
        'mime_type': 'audio/mp4',
        'content_length': 5123456,
        'duration_ms': 214000,
        'format': 'm4a',
      },
      'fallback': null,
      'reason': null,
      'retry_after_seconds': null,
    };

    test('AVAILABLE carries a stream; the request is contract-valid', () async {
      cloud.backend.on(
        'POST /v1/playback/resolve',
        (_) => ok('ResolveResponse', available()),
      );
      final result = await api.resolve(
        provider: 'youtube',
        providerTrackId: 'dQw4w9WgXcQ',
        supportedContainers: const ['m4a', 'mp3'],
      );
      bodyIsValid('POST /v1/playback/resolve', 'ResolveRequest');
      final hit = result as ResolveAvailable;
      expect(hit.assetId, _id1);
      expect(hit.stream.url.host, 's3.example.com');
      expect(hit.stream.contentLength, 5123456);
      expect(hit.stream.toString(), isNot(contains('sig=')));
    });

    test('NOT_FOUND and TEMPORARILY_UNAVAILABLE decode', () async {
      cloud.backend.on(
        'POST /v1/playback/resolve',
        (_) => ok('ResolveResponse', {
          'status': 'NOT_FOUND',
          'fallback': 'ALLOWED',
          'reason': 'FORMAT_UNSUPPORTED',
        }),
      );
      expect(
        await api.resolve(provider: 'youtube', providerTrackId: 'a'),
        const ResolveNotFound(NotFoundReason.formatUnsupported),
      );
      cloud.backend.on(
        'POST /v1/playback/resolve',
        (_) => ok('ResolveResponse', {
          'status': 'TEMPORARILY_UNAVAILABLE',
          'fallback': 'ALLOWED',
          'retry_after_seconds': 30,
        }),
      );
      expect(
        await api.resolve(provider: 'youtube', providerTrackId: 'a'),
        const ResolveTemporarilyUnavailable(30),
      );
    });

    test(
      'AVAILABLE without a stream is rejected, never half-trusted',
      () async {
        cloud.backend.on(
          'POST /v1/playback/resolve',
          (_) => const FakeReply(200, {'status': 'AVAILABLE'}),
        );
        await expectLater(
          api.resolve(provider: 'youtube', providerTrackId: 'a'),
          throwsA(isA<OwlSonicApiException>()),
        );
      },
    );

    test('a stream URL without a host is rejected', () async {
      final bad = available();
      (bad['stream']! as Map)['url'] = '/relative';
      cloud.backend.on('POST /v1/playback/resolve', (_) => FakeReply(200, bad));
      await expectLater(
        api.resolve(provider: 'youtube', providerTrackId: 'a'),
        throwsA(isA<OwlSonicApiException>()),
      );
    });

    test('429 keeps Retry-After for the resolver', () async {
      cloud.backend.on(
        'POST /v1/playback/resolve',
        (_) => FakeReply.error(
          429,
          'RATE_LIMITED',
          retryable: true,
          headers: {
            'retry-after': ['12'],
          },
        ),
      );
      await expectLater(
        api.resolve(provider: 'youtube', providerTrackId: 'a'),
        throwsA(
          isA<OwlSonicApiException>().having(
            (e) => e.retryAfter,
            'retryAfter',
            const Duration(seconds: 12),
          ),
        ),
      );
    });

    test('availability: batch body is valid, 1..50 refs enforced', () async {
      cloud.backend.on(
        'POST /v1/playback/availability',
        (_) => ok('AvailabilityResponse', {
          'items': [
            {
              'provider': 'youtube',
              'provider_track_id': 'a',
              'available': true,
            },
            {
              'provider': 'spotify',
              'provider_track_id': 'b',
              'available': false,
            },
          ],
        }),
      );
      final items = await api.availability([
        (provider: 'youtube', providerTrackId: 'a'),
        (provider: 'spotify', providerTrackId: 'b'),
      ]);
      bodyIsValid('POST /v1/playback/availability', 'AvailabilityRequest');
      expect(items.map((e) => e.available), [true, false]);
      expect(() => api.availability(const []), throwsArgumentError);
      expect(
        () => api.availability([
          for (var i = 0; i < 51; i++)
            (provider: 'youtube', providerTrackId: '$i'),
        ]),
        throwsArgumentError,
      );
    });

    test('report sends a contract reason', () async {
      cloud.backend.on(
        'POST /v1/playback/report',
        (_) => ok('ReportAccepted', {'accepted': true}, 202),
      );
      await api.report(_id1, PlaybackReportReason.wrongAudio);
      bodyIsValid('POST /v1/playback/report', 'ReportRequest');
    });
  });

  group('sharing', () {
    Map<String, Object?> state({required bool on}) => {
      'contribute_shared_audio': on,
      'accepted_consent_version': on ? 1 : null,
      'current_consent_version': 1,
      'reconsent_required': !on,
    };

    test('default off, then opt in with the current consent version', () async {
      cloud.backend.on(
        'GET /v1/me/sharing',
        (_) => ok('SharingState', state(on: false)),
      );
      final off = await api.sharing();
      expect(off.contributeSharedAudio, isFalse);
      expect(off.reconsentRequired, isTrue);

      cloud.backend.on(
        'PUT /v1/me/sharing',
        (_) => ok('SharingState', state(on: true)),
      );
      final on = await api.setSharing(
        contribute: true,
        consentVersion: off.currentConsentVersion,
      );
      bodyIsValid('PUT /v1/me/sharing', 'SharingUpdate');
      expect(on.contributeSharedAudio, isTrue);
    });

    test('a stale consent version surfaces CONSENT_VERSION_MISMATCH', () async {
      cloud.backend.on(
        'PUT /v1/me/sharing',
        (_) => FakeReply.error(409, 'CONSENT_VERSION_MISMATCH'),
      );
      await expectLater(
        api.setSharing(contribute: true, consentVersion: 1),
        throwsA(
          isA<OwlSonicApiException>().having(
            (e) => e.code,
            'code',
            'CONSENT_VERSION_MISMATCH',
          ),
        ),
      );
    });
  });

  group('audio ingestion', () {
    final sha = 'ab' * 32;
    Map<String, Object?> view(String state, {String? assetId}) => {
      'id': _id2,
      'state': state,
      'purpose': 'shared_candidate',
      'source_sha256': sha,
      'size_bytes': 5,
      'claim': {
        'provider': 'owlsonic_fixture',
        'provider_track_id': 'fx-1',
        'catalog_track_id': null,
      },
      'hints': {'artist': null, 'duration_ms': null, 'title': null},
      'asset_id': assetId,
      'reject_code': null,
      'retry_after_seconds': null,
      'created_at': _time,
      'updated_at': _time,
      'expires_at': '2026-10-24T10:00:00Z',
    };

    test('create sends Idempotency-Key and a contract-valid body', () async {
      cloud.backend.on(
        'POST /v1/audio-ingestions',
        (_) => ok('IngestionView', view('created'), 201),
      );
      final created = await api.createIngestion(
        idempotencyKey: 'key-0123456789abcdef',
        sourceSha256: sha,
        sizeBytes: 5,
        claim: const IngestionClaim(
          provider: 'owlsonic_fixture',
          providerTrackId: 'fx-1',
        ),
      );
      bodyIsValid('POST /v1/audio-ingestions', 'IngestionCreate');
      expect(
        cloud.backend
            .to('POST /v1/audio-ingestions')
            .single
            .headers['Idempotency-Key'],
        'key-0123456789abcdef',
      );
      expect(created.state, IngestionServerState.created);
    });

    test('upload streams the exact bytes with Content-Length', () async {
      final bytes = Uint8List.fromList([1, 2, 3, 4, 5]);
      cloud.backend.on(
        'PUT /v1/audio-ingestions/$_id2/content',
        (_) => ok('IngestionView', view('uploaded')),
      );
      var opened = 0;
      final result = await api.uploadIngestionContent(
        _id2,
        length: bytes.length,
        openStream: () {
          opened++;
          return Stream.value(bytes);
        },
      );
      final request = cloud.backend
          .to('PUT /v1/audio-ingestions/$_id2/content')
          .single;
      expect(request.body, bytes);
      expect(request.headers['Content-Length'], '5');
      expect(request.headers['Content-Type'], 'application/octet-stream');
      expect(opened, 1);
      expect(result.state, IngestionServerState.uploaded);
    });

    test(
      'state poll, list, finalize and cancel use the contract routes',
      () async {
        cloud.backend
          ..on(
            'GET /v1/audio-ingestions/$_id2',
            (_) => ok('IngestionView', view('processed')),
          )
          ..on(
            'GET /v1/audio-ingestions',
            (_) => ok('IngestionPage', {
              'items': [view('uploading')],
              'next_cursor': null,
            }),
          )
          ..on(
            'POST /v1/audio-ingestions/$_id2/finalize',
            (_) => ok('IngestionView', view('finalized', assetId: _id3)),
          )
          ..on(
            'DELETE /v1/audio-ingestions/$_id2',
            (_) => const FakeReply(204),
          );
        expect(
          (await api.ingestion(_id2)).state,
          IngestionServerState.processed,
        );
        final page = await api.ingestions(
          state: IngestionServerState.uploading,
        );
        expect(page.items.single.state, IngestionServerState.uploading);
        expect(
          cloud.backend.to('GET /v1/audio-ingestions').single.query['state'],
          'uploading',
        );
        final done = await api.finalizeIngestion(_id2);
        expect(done.state, IngestionServerState.finalized);
        expect(done.assetId, _id3);
        await api.cancelIngestion(_id2);
      },
    );

    test('an unknown server state is tolerated as unknown', () async {
      final v = view('created')..['state'] = 'quantum';
      cloud.backend.on(
        'GET /v1/audio-ingestions/$_id2',
        (_) => FakeReply(200, v),
      );
      expect((await api.ingestion(_id2)).state, IngestionServerState.unknown);
    });
  });

  group('unified library', () {
    test('upsert external: body valid, fixture decoded', () async {
      cloud.backend.on(
        'POST /v1/library/external',
        (_) => ok('ExternalItem', fixture('external_item_created'), 201),
      );
      final item = await api.upsertExternal(
        provider: 'spotify',
        providerTrackId: 'sp-0001',
        title: 'Song',
        artistName: 'Artist',
      );
      bodyIsValid('POST /v1/library/external', 'ExternalItemIn');
      expect(item.provider, isNotEmpty);
      expect(item.favorite, isA<bool>());
    });

    test('list page, favorite patch, delete', () async {
      cloud.backend
        ..on(
          'GET /v1/library/external',
          (_) => ok('ExternalPage', fixture('external_items_page')),
        )
        ..on(
          'PATCH /v1/library/external/$_id1',
          (_) => ok('ExternalItem', fixture('external_item_created')),
        )
        ..on('DELETE /v1/library/external/$_id1', (_) => const FakeReply(204));
      final page = await api.externalItems();
      expect(page.items, isNotEmpty);
      await api.setExternalFavorite(_id1, true);
      bodyIsValid('PATCH /v1/library/external/$_id1', 'ExternalItemPatch');
      await api.deleteExternal(_id1);
    });

    test('limit exceeded is a typed error', () async {
      cloud.backend.on(
        'POST /v1/library/external',
        (_) => FakeReply(409, fixture('error_library_limit_exceeded')),
      );
      await expectLater(
        api.upsertExternal(
          provider: 'spotify',
          providerTrackId: 'x',
          title: 't',
        ),
        throwsA(
          isA<OwlSonicApiException>().having(
            (e) => e.code,
            'code',
            'LIBRARY_LIMIT_EXCEEDED',
          ),
        ),
      );
    });

    test('playlist refs decode mixed track and external entries', () async {
      cloud.backend.on(
        'GET /v1/playlists/$_id1/refs',
        (_) => ok('PlaylistRefs', fixture('playlist_refs')),
      );
      final refs = await api.playlistRefs(_id1);
      expect(refs.items.map((e) => e.ref.runtimeType), [
        TrackItemRef,
        ExternalLibraryRef,
      ]);
      expect(refs.items.map((e) => e.position), [0, 1]);
    });

    test(
      'adding to a playlist sends the capability header when declared',
      () async {
        cloud.backend.on(
          'POST /v1/playlists/$_id1/external-items',
          (_) => ok('PlaylistRefOut', {
            'id': _id2,
            'position': 0,
            'ref': {
              'kind': 'external',
              'external_item_id': _id3,
              'track_id': null,
            },
            'title': 'Song',
            'artist_name': null,
            'album_title': null,
            'available': true,
          }, 201),
        );
        await api.addExternalToPlaylist(
          _id1,
          entryId: _id2,
          externalItemId: _id3,
          capabilities: const ClientCapabilities({'sync-ext.v1'}),
        );
        final request = cloud.backend
            .to('POST /v1/playlists/$_id1/external-items')
            .single;
        expect(request.headers[ClientCapabilities.headerName], 'sync-ext.v1');
        bodyIsValid(
          'POST /v1/playlists/$_id1/external-items',
          'PlaylistExternalItemCreate',
        );
      },
    );

    test('CLIENT_UPGRADE_REQUIRED is surfaced by code', () async {
      cloud.backend.on(
        'POST /v1/playlists/$_id1/external-items',
        (_) => FakeReply(409, fixture('error_client_upgrade_required')),
      );
      await expectLater(
        api.addExternalToPlaylist(_id1, entryId: _id2, externalItemId: _id3),
        throwsA(
          isA<OwlSonicApiException>().having(
            (e) => e.code,
            'code',
            'CLIENT_UPGRADE_REQUIRED',
          ),
        ),
      );
    });

    test(
      'external play events and progress bodies are contract-valid',
      () async {
        cloud.backend
          ..on(
            'POST /v1/history/external-events',
            (_) => ok('PlayEventsResult', {'accepted': 1, 'duplicates': 0}),
          )
          ..on(
            'PUT /v1/me/progress',
            (_) => ok('ProgressResult', {
              'applied': true,
              'progress': {
                'ref': {'kind': 'external', 'id': _id3},
                'position_ms': 1000,
                'duration_ms': 200000,
                'client_updated_at': _time,
                'updated_at': _time,
              },
            }),
          );
        final result = await api.reportExternalPlays([
          ExternalPlayEvent(
            id: _id1,
            externalItemId: _id3,
            playedAt: DateTime.utc(2026, 10, 23),
            listenedMs: 1000,
          ),
        ]);
        expect(result.accepted, 1);
        bodyIsValid(
          'POST /v1/history/external-events',
          'ExternalPlayEventsRequest',
        );

        final progress = await api.putProgress(
          ref: const ExternalLibraryRef(_id3),
          positionMs: 1000,
          durationMs: 200000,
          clientUpdatedAt: DateTime.utc(2026, 10, 23),
        );
        bodyIsValid('PUT /v1/me/progress', 'ProgressIn');
        expect(progress.applied, isTrue);
      },
    );
  });

  group('home and wave', () {
    test('home fixture decodes with honest empty sections', () async {
      cloud.backend.on(
        'GET /v1/home',
        (_) => ok('HomeResponse', fixture('home')),
      );
      final feed = await api.home();
      expect(
        feed.sections.map((s) => s.id),
        contains(HomeSectionId.recommended),
      );
      final popular = feed.sections.firstWhere(
        (s) => s.id == HomeSectionId.popular,
      );
      expect(popular.items, isEmpty);
      expect(feed.waveModes.balanced, isTrue);
    });

    test(
      'wave candidates fixture decodes with its full embedding; kinds is a comma list',
      () async {
        cloud.backend.on(
          'GET /v1/wave/candidates',
          (_) => ok('WavePage', fixture('wave_candidates')),
        );
        final page = await api.waveCandidates(
          kinds: const {'shared', 'cloud_catalog'},
        );
        final first = page.items.first;
        expect(first.kind, WaveRefKind.sharedAsset);
        expect(first.providerHint, isNotNull);
        expect(first.analysis.embeddingDimension, 512);
        expect(
          first.analysis.embedding,
          hasLength(first.analysis.embeddingDimension),
        );
        expect(
          cloud.backend.to('GET /v1/wave/candidates').single.query['kinds'],
          'cloud_catalog,shared',
        );
      },
    );

    test('a candidate whose embedding length lies is rejected', () async {
      final json =
          jsonDecode(jsonEncode(fixture('wave_candidates')))
              as Map<String, dynamic>;
      final analysis =
          (json['items'] as List).first['analysis'] as Map<String, dynamic>;
      analysis['embedding_dimension'] =
          (analysis['embedding_dimension'] as int) + 1;
      cloud.backend.on('GET /v1/wave/candidates', (_) => FakeReply(200, json));
      await expectLater(
        api.waveCandidates(),
        throwsA(isA<OwlSonicApiException>()),
      );
    });

    test('INVALID_WAVE_CURSOR is typed', () async {
      cloud.backend.on(
        'GET /v1/wave/candidates',
        (_) => FakeReply(400, fixture('error_invalid_wave_cursor')),
      );
      await expectLater(
        api.waveCandidates(cursor: 'bad'),
        throwsA(
          isA<OwlSonicApiException>().having(
            (e) => e.code,
            'code',
            'INVALID_WAVE_CURSOR',
          ),
        ),
      );
    });

    test('home section page decodes', () async {
      cloud.backend.on(
        'GET /v1/home/sections/recent_library',
        (_) => ok('SectionPage', {
          'id': 'recent_library',
          'items': <Object>[],
          'next_cursor': null,
        }),
      );
      final page = await api.homeSection('recent_library');
      expect(page.id, HomeSectionId.recentLibrary);
    });
  });

  group('contract 2.0 beta additions', () {
    test(
      'save shared asset: 201 then 200 decode the same item; no body',
      () async {
        var n = 0;
        cloud.backend.on('POST /v1/library/shared-assets/$_id1/save', (_) {
          n++;
          return n == 1
              ? ok('ExternalItem', fixture('library_shared_asset_saved'), 201)
              : ok('ExternalItem', fixture('library_shared_asset_saved_again'));
        });
        final first = await api.saveSharedAsset(_id1);
        final again = await api.saveSharedAsset(_id1);
        expect(again.id, first.id);
        final sent = cloud.backend.to(
          'POST /v1/library/shared-assets/$_id1/save',
        );
        expect(sent, hasLength(2));
        expect(
          sent.first.body,
          anyOf(
            isNull,
            isEmpty,
            isA<Map>().having((m) => m.isEmpty, 'empty', true),
          ),
        );
      },
    );

    test(
      'save of an ineligible asset is 404 SHARED_ASSET_NOT_FOUND, nothing invented',
      () async {
        cloud.backend.on(
          'POST /v1/library/shared-assets/$_id1/save',
          (_) => FakeReply(404, fixture('error_shared_asset_not_found')),
        );
        await expectLater(
          api.saveSharedAsset(_id1),
          throwsA(
            isA<OwlSonicApiException>()
                .having((e) => e.statusCode, 'status', 404)
                .having((e) => e.code, 'code', 'SHARED_ASSET_NOT_FOUND'),
          ),
        );
      },
    );

    test(
      'More like this: seed_asset_id is sent; similarity and seed decode',
      () async {
        cloud.backend.on(
          'GET /v1/wave/candidates',
          (_) => ok('WavePage', fixture('wave_more_like_this')),
        );
        final page = await api.waveCandidates(
          seedAssetId: _id1,
          kinds: {'shared'},
        );
        expect(
          cloud.backend
              .to('GET /v1/wave/candidates')
              .single
              .query['seed_asset_id'],
          _id1,
        );
        expect(page.seed?.status, WaveSeedStatus.ok);
        expect(page.items, isNotEmpty);
        expect(page.items.every((c) => c.similarity != null), isTrue);
      },
    );

    test(
      'a seed that is not analysed is an explicit EMPTY 200, not an error',
      () async {
        cloud.backend.on(
          'GET /v1/wave/candidates',
          (_) =>
              ok('WavePage', fixture('wave_more_like_this_seed_not_analyzed')),
        );
        final page = await api.waveCandidates(seedAssetId: _id1);
        expect(page.items, isEmpty);
        expect(page.seed?.status, WaveSeedStatus.seedNotAnalyzed);
      },
    );

    test(
      'an unavailable seed is 404 and an unseeded page has no seed or similarity',
      () async {
        cloud.backend.on(
          'GET /v1/wave/candidates',
          (_) => FakeReply(404, fixture('error_wave_seed_not_found')),
        );
        await expectLater(
          api.waveCandidates(seedAssetId: _id1),
          throwsA(
            isA<OwlSonicApiException>().having(
              (e) => e.statusCode,
              'status',
              404,
            ),
          ),
        );
        cloud.backend.on(
          'GET /v1/wave/candidates',
          (_) => ok('WavePage', fixture('wave_candidates')),
        );
        final plain = await api.waveCandidates();
        expect(plain.seed, isNull);
        expect(plain.items.every((c) => c.similarity == null), isTrue);
      },
    );

    for (final (name, status) in [
      ('awaiting_verification', PublicationStatus.awaitingVerification),
      ('verified_shared_ready', PublicationStatus.verifiedSharedReady),
      ('temporarily_unavailable', PublicationStatus.temporarilyUnavailable),
      ('revoked', PublicationStatus.revoked),
    ]) {
      test(
        'publication_status $name decodes, separate from the upload state',
        () async {
          cloud.backend.on(
            'GET /v1/audio-ingestions/$_id1',
            (_) => ok('IngestionView', fixture('ingestion_publication_$name')),
          );
          final view = await api.ingestion(_id1);
          expect(view.publicationStatus, status);
        },
      );
    }

    test(
      'an old server without publication_status reads as not submitted; an unknown value is never "available"',
      () {
        final base = Map<String, dynamic>.from(
          fixture('ingestion_publication_awaiting_verification') as Map,
        );
        expect(PublicationStatus.parse(null), PublicationStatus.notSubmitted);
        expect(
          PublicationStatus.parse('something_new'),
          PublicationStatus.unknown,
        );
        expect(base.containsKey('publication_status'), isTrue);
      },
    );

    test('playback error fixtures are valid ErrorResponse bodies', () {
      for (final name in [
        'error_playback_invalid_asset_id',
        'error_playback_rate_limited',
        'error_playback_unauthorized',
      ]) {
        expect(
          contract.validate('ErrorResponse', fixture(name)),
          isEmpty,
          reason: name,
        );
      }
    });

    test(
      'Spec 017: home_with_charts, chart pages, stale/degraded, and region query decode cleanly',
      () async {
        cloud.backend.on(
          'GET /v1/home',
          (_) => ok('HomeResponse', fixture('home_with_charts')),
        );
        final feed = await api.home(region: 'US');
        expect(cloud.backend.to('GET /v1/home').single.query['region'], 'US');

        final spotifyTop = feed.sections.firstWhere(
          (s) => s.id == HomeSectionId.spotifyTop,
        );
        expect(spotifyTop.status, HomeSectionStatus.ok);
        expect(spotifyTop.chart?.provider, 'spotify');
        expect(spotifyTop.chart?.freshness, ChartFreshness.fresh);
        expect(spotifyTop.items.first.kind, HomeRefKind.sharedAsset);
        expect(spotifyTop.items.first.chart?.rank, 1);
        expect(spotifyTop.items.first.providerHint?.provider, 'spotify');
        expect(spotifyTop.items[1].kind, HomeRefKind.chartEntry);
        expect(spotifyTop.items[1].chart?.rank, 2);

        cloud.backend.on(
          'GET /v1/home/sections/spotify_top',
          (_) => ok('SectionPage', fixture('home_chart_section_page_1')),
        );
        final chartPage = await api.homeSection('spotify_top', region: 'US');
        expect(
          cloud.backend
              .to('GET /v1/home/sections/spotify_top')
              .single
              .query['region'],
          'US',
        );
        expect(chartPage.id, HomeSectionId.spotifyTop);
        expect(chartPage.chart, isNotNull);
        expect(chartPage.items, isNotEmpty);

        cloud.backend.on(
          'GET /v1/home',
          (_) => ok('HomeResponse', fixture('home_chart_stale_degraded')),
        );
        final staleFeed = await api.home();
        final staleSection = staleFeed.sections.firstWhere(
          (s) => s.chart?.freshness == ChartFreshness.stale,
        );
        expect(staleSection.status, HomeSectionStatus.degraded);
      },
    );

    test(
      'Spec 021: PUT and DELETE /v1/wave/feedback validate against OpenAPI 2.0 contract',
      () async {
        cloud.backend
          ..on(
            'PUT /v1/wave/feedback',
            (_) => ok('WaveFeedbackOut', {
              'asset_id': _id1,
              'signal': 'dont_recommend',
              'updated_at': _time,
            }),
          )
          ..on('DELETE /v1/wave/feedback/$_id1', (_) => const FakeReply(204));

        final saved = await api.putWaveFeedback(
          _id1,
          WaveFeedbackSignal.dontRecommend,
        );
        bodyIsValid('PUT /v1/wave/feedback', 'WaveFeedbackIn');
        expect(saved.assetId, _id1);
        expect(saved.signal, WaveFeedbackSignal.dontRecommend);

        await api.deleteWaveFeedback(_id1);
        expect(
          cloud.backend.to('DELETE /v1/wave/feedback/$_id1'),
          hasLength(1),
        );
      },
    );
  });
}
