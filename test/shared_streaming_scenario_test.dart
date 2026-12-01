// StreamAudioResponse is experimental in just_audio 0.10, like the sources.
// ignore_for_file: experimental_member_use

import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/audio_player/cloud_stream_audio_source.dart';
import 'package:owlsonic/core/services/audio_player/shared_stream_source_factory.dart';
import 'package:owlsonic/core/services/ingestion/audio_ingestion_worker.dart';
import 'package:owlsonic/core/services/ingestion/file_digest_service.dart';
import 'package:owlsonic/core/services/ingestion/ingestion_policy.dart';
import 'package:owlsonic/core/services/playback/owlsonic_shared_gateway.dart';
import 'package:owlsonic/core/services/playback/shared_source_resolver.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/ingestion/audio_ingestion_job_store.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/ingestion/audio_ingestion_job.dart';
import 'package:owlsonic/layers/domain/entities/playable_ref.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

import 'support/fake_owlsonic_backend.dart';
import 'support/openapi_validator.dart';

/// Account A contributes a file, an operator verifies it, account B resolves
/// and streams it with Range, then it is revoked.
///
/// THIS IS NOT AN END-TO-END TEST. The backend is a model written from the
/// pinned contract (every response is validated against it) and the storage is
/// a loopback server. It checks that the client pieces compose correctly; the
/// real two-account run against a deployed backend is BLOCKED_EXTERNAL.
class _World {
  _World(this.contract, this.storage);
  final OpenApiContract contract;
  final HttpServer storage;

  final sessions = <String, Map<String, Object?>>{};
  final byKey = <String, String>{};
  final assets = <String, Uint8List>{}; // asset id -> bytes
  final links = <String, String>{}; // 'provider:id' -> asset id (verified)
  final revokedAssets = <String>{};
  var n = 0;
  final storageHits = <String>[];

  String id() => '018f2c3a-0000-7000-8000-${(++n).toString().padLeft(12, '0')}';

  void verify(String providerKey, String assetId) =>
      links[providerKey] = assetId;
  void revoke(String assetId) {
    revokedAssets.add(assetId);
    links.removeWhere((_, v) => v == assetId);
  }

  void install(FakeOwlSonicBackend b, {required bool sharingOn}) {
    FakeReply ok(String schema, Map<String, Object?> body, [int status = 200]) {
      final errors = contract.validate(schema, body);
      if (errors.isNotEmpty) throw StateError('$schema invalid: $errors');
      return FakeReply(status, body);
    }

    Map<String, Object?> view(String sid) {
      final s = sessions[sid]!;
      return {
        'id': sid,
        'state': s['state'],
        'purpose': 'shared_candidate',
        'source_sha256': s['sha'],
        'size_bytes': s['size'],
        'claim': s['claim'],
        'hints': {'artist': null, 'duration_ms': null, 'title': null},
        'asset_id': s['asset'],
        'reject_code': null,
        'retry_after_seconds': null,
        'created_at': '2026-10-23T10:00:00Z',
        'updated_at': '2026-10-23T10:00:00Z',
        'expires_at': '2026-10-24T10:00:00Z',
      };
    }

    b.on(
      'GET /v1/me/sharing',
      (_) => FakeReply(200, {
        'contribute_shared_audio': sharingOn,
        'accepted_consent_version': 1,
        'current_consent_version': 1,
        'reconsent_required': false,
      }),
    );
    b.on('POST /v1/audio-ingestions', (r) {
      final key = r.headers['Idempotency-Key'] as String;
      if (byKey[key] != null) return ok('IngestionView', view(byKey[key]!));
      final sid = id();
      final body = r.json;
      sessions[sid] = {
        'state': 'created',
        'sha': body['source_sha256'],
        'size': body['size_bytes'],
        'claim': {
          'provider': (body['claim'] as Map)['provider'],
          'provider_track_id': (body['claim'] as Map)['provider_track_id'],
          'catalog_track_id': null,
        },
        'asset': null,
      };
      byKey[key] = sid;
      return ok('IngestionView', view(sid), 201);
    });
    for (var i = 1; i <= 30; i++) {
      final sid = '018f2c3a-0000-7000-8000-${i.toString().padLeft(12, '0')}';
      b.on('GET /v1/audio-ingestions/$sid', (_) {
        final s = sessions[sid];
        if (s == null) return FakeReply.error(404, 'AUDIO_INGESTION_NOT_FOUND');
        if (s['state'] == 'uploaded') s['state'] = 'processed';
        return ok('IngestionView', view(sid));
      });
      b.on('PUT /v1/audio-ingestions/$sid/content', (r) {
        final s = sessions[sid]!;
        final bytes = r.body as Uint8List;
        if (sha256.convert(bytes).toString() != s['sha']) {
          return FakeReply.error(422, 'UPLOAD_INTEGRITY_FAILED');
        }
        s['bytes'] = bytes;
        s['state'] = 'uploaded';
        return ok('IngestionView', view(sid));
      });
      b.on('POST /v1/audio-ingestions/$sid/finalize', (_) {
        final s = sessions[sid]!;
        // A finalized contribution is only a CANDIDATE: no link is verified.
        final asset = id();
        assets[asset] = s['bytes']! as Uint8List;
        s['asset'] = asset;
        s['state'] = 'finalized';
        return ok('IngestionView', view(sid));
      });
    }
    b.on('POST /v1/playback/resolve', (r) {
      final key = '${r.json['provider']}:${r.json['provider_track_id']}';
      final asset = links[key];
      if (asset == null) {
        return ok('ResolveResponse', {
          'status': 'NOT_FOUND',
          'fallback': 'ALLOWED',
          'reason': 'NO_ASSET',
        });
      }
      return ok('ResolveResponse', {
        'status': 'AVAILABLE',
        'asset_id': asset,
        'stream': {
          'url': 'http://127.0.0.1:${storage.port}/$asset?sig=${++n}',
          'expires_at': '2099-01-01T00:00:00Z',
          'expires_in': 900,
          'accept_ranges': true,
          'mime_type': 'audio/mp4',
          'content_length': assets[asset]!.length,
          'duration_ms': 1000,
          'format': 'm4a',
        },
      });
    });
  }
}

void main() {
  late HttpServer storage;
  late _World world;
  late Directory dir;

  setUp(() async {
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
    addTearDown(() => SharedPreferencesAsyncPlatform.instance = null);
    storage = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    world = _World(
      OpenApiContract.load('docs/contract/openapi.2.0.json'),
      storage,
    );
    storage.listen((request) async {
      final asset = request.uri.path.substring(1);
      world.storageHits.add(
        '${request.uri.path} ${request.headers.value('range')}',
      );
      final response = request.response;
      final bytes = world.assets[asset];
      if (bytes == null || world.revokedAssets.contains(asset)) {
        response.statusCode = HttpStatus.forbidden;
        await response.close();
        return;
      }
      final range = RegExp(
        r'bytes=(\d+)-(\d*)',
      ).firstMatch(request.headers.value('range') ?? '');
      if (range == null) {
        response.contentLength = bytes.length;
        response.add(bytes);
      } else {
        final from = int.parse(range.group(1)!);
        final to = range.group(2)!.isEmpty
            ? bytes.length - 1
            : int.parse(range.group(2)!);
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $from-$to/${bytes.length}',
        );
        response.contentLength = to - from + 1;
        response.add(bytes.sublist(from, to + 1));
      }
      await response.close();
    });
    addTearDown(() => storage.close(force: true));
    dir = await Directory.systemTemp.createTemp('owl_scenario_');
    addTearDown(() => dir.delete(recursive: true));
  });

  test(
    'A contributes, an operator verifies, B streams with Range, revocation stops it',
    () async {
      final audio = Uint8List.fromList(
        List.generate(6000, (i) => (i * 7) % 256),
      );
      File('${dir.path}/song.m4a').writeAsBytesSync(audio);

      // ── Account A: contributes a complete file it fetched from a provider.
      final cloudA = FakeCloud(initialTokens: tokens());
      await cloudA.session.restore();
      world.install(cloudA.backend, sharingOn: true);
      final dbA = AppDatabase(NativeDatabase.memory());
      addTearDown(dbA.close);
      await dbA
          .into(dbA.trackTable)
          .insert(
            TrackTableCompanion.insert(
              id: 'tA',
              title: 'Song',
              sourceType: 'youtube',
              sourceUri: 'x',
              pathToFile: const Value('song.m4a'),
            ),
          );
      final scopeA = AccountScope()..change('acc-a');
      final store = AudioIngestionJobStore(dbA);
      final job = await store.enqueue(
        ownerKey: 'acc-a',
        trackId: 'tA',
        filePath: 'song.m4a',
        consentGiven: true,
        claimProvider: 'owlsonic_fixture',
        claimProviderTrackId: 'fx-0001',
      );
      final worker = AudioIngestionWorker(
        store: store,
        api: OwlSonic2Api(cloudA.client),
        digests: FileDigestService(appDir: dir.path),
        scope: scopeA,
        settings: IngestionPolicySettings.new,
        conditions: () async =>
            const DeviceConditions(network: NetworkKind.unmetered),
        cellular: CellularUsageLedger(preferences: SharedPreferencesAsync()),
        ingestionEnabled: () => true,
        pollDelay: Duration.zero,
      );
      await worker.runOnce();
      expect((await store.get(job.id))!.state, AudioIngestionState.done);
      expect(world.assets, hasLength(1), reason: 'the file is on the server');
      final assetId = world.assets.keys.single;

      // ── Account B: cloud-first lookup.
      final cloudB = FakeCloud(initialTokens: tokens());
      await cloudB.session.restore();
      world.install(cloudB.backend, sharingOn: false);
      var clock = DateTime.utc(2026, 10, 23, 12);
      final resolver = SharedSourceResolver(
        gateway: OwlSonicSharedGateway(OwlSonic2Api(cloudB.client)),
        now: () => clock,
      )..setOwner('acc-b');
      const ref = ProviderRef('owlsonic_fixture', 'fx-0001');

      // Finalized is not verified: nothing is served yet, B falls back.
      expect(
        ((await resolver.choose(ref)) as UseProvider).reason,
        FallbackReason.notFound,
      );

      // An operator verifies the link. B's cached NOT_FOUND expires.
      world.verify('owlsonic_fixture:fx-0001', assetId);
      clock = clock.add(const Duration(minutes: 3));
      final choice = await resolver.choose(ref);
      expect(choice, isA<UseShared>());

      // B streams: full read equals A's bytes; a seek is a real ranged read.
      final source =
          buildSharedStreamSource(
                ProviderItemRef.of(ref.provider, ref.providerTrackId),
                ResolverSharedStreamLocator(resolver),
              )
              as SharedStreamAudioSource;
      Future<Uint8List> read(int? s, int? e) async {
        final out = BytesBuilder();
        await for (final c in (await source.request(s, e)).stream) {
          out.add(c);
        }
        return out.toBytes();
      }

      expect(await read(null, null), audio);
      expect(await read(2000, 2300), audio.sublist(2000, 2300));
      expect(world.storageHits.last, endsWith('bytes=2000-2299'));

      // Revocation: the lookup stops answering, the old URL is refused.
      world.revoke(assetId);
      clock = clock.add(const Duration(minutes: 20));
      await expectLater(read(10, 20), throwsA(anything));
      expect(
        ((await resolver.choose(ref)) as UseProvider).reason,
        FallbackReason.notFound,
      );

      // Nothing but OwlSonic routes and the object store was contacted.
      final routes = [
        ...cloudA.backend.requests,
        ...cloudB.backend.requests,
      ].map((r) => r.path);
      expect(routes.every((p) => p.startsWith('/v1/')), isTrue);
      // A's private Cloud data never became resolvable: only the contributed
      // identity ever resolved, and account B holds no session of A's.
      expect(world.links, isEmpty);
      expect(cloudB.backend.to('POST /v1/audio-ingestions'), isEmpty);
    },
  );
}
