// StreamAudioResponse is experimental in just_audio 0.10, like the sources.
// ignore_for_file: experimental_member_use

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/audio_player/cloud_stream_audio_source.dart';
import 'package:owlsonic/core/services/audio_player/shared_stream_source_factory.dart';
import 'package:owlsonic/core/services/playback/owlsonic_shared_gateway.dart';
import 'package:owlsonic/core/services/playback/playback_resolver.dart';
import 'package:owlsonic/core/services/playback/shared_playback_launcher.dart';
import 'package:owlsonic/core/services/playback/shared_source_resolver.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/shared_playable/shared_playable_snapshot_store.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/data/repositories/playback_session_repository_impl.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/layers/domain/entities/playable_ref.dart';
import 'package:owlsonic/layers/domain/entities/playback_session.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';

import 'support/fake_owlsonic_backend.dart';
import 'support/openapi_validator.dart';

const _asset = '018f2c3a-0000-7000-8000-0000000000a5';

Object fixture(String name) =>
    jsonDecode(
          File('test/contract/fixtures/$name.json')
              .readAsStringSync()
              .replaceAllMapped(
                RegExp(r'<uuid-(\d+)>'),
                (m) => '018f2c3a-0000-7000-8000-${m[1]!.padLeft(12, '0')}',
              )
              .replaceAll('<timestamp>', '2099-01-01T00:00:00Z')
              .replaceAll(
                RegExp(r'<signed-url[^>]*>'),
                'https://storage.example.com/a?sig=x',
              ),
        )
        as Object;

void main() {
  final contract = OpenApiContract.load('docs/contract/openapi.2.0.json');

  group('POST /v1/playback/assets/{id}/resolve', () {
    late FakeCloud cloud;
    late OwlSonic2Api api;

    setUp(() async {
      cloud = FakeCloud(initialTokens: tokens());
      await cloud.session.restore();
      api = OwlSonic2Api(cloud.client);
    });

    test('AVAILABLE decodes the contract fixture', () async {
      cloud.backend.on(
        'POST /v1/playback/assets/$_asset/resolve',
        (_) => FakeReply(200, fixture('playback_asset_resolve_available')),
      );
      final r = await api.resolveAsset(
        _asset,
        supportedContainers: const ['mp3'],
      );
      final hit = r as ResolveAvailable;
      expect(hit.stream.mimeType, 'audio/mpeg');
      expect(hit.stream.contentLength, 4096);
      final request = cloud.backend
          .to('POST /v1/playback/assets/$_asset/resolve')
          .single;
      expect(contract.validate('ResolveAssetRequest', request.body), isEmpty);
      expect(request.json, {
        'client': {
          'supported_containers': ['mp3'],
        },
      });
    });

    test('the body is optional: an empty object is valid', () async {
      cloud.backend.on(
        'POST /v1/playback/assets/$_asset/resolve',
        (_) => FakeReply(200, fixture('playback_asset_resolve_no_asset')),
      );
      expect(
        await api.resolveAsset(_asset),
        const ResolveNotFound(NotFoundReason.noAsset),
      );
      final request = cloud.backend
          .to('POST /v1/playback/assets/$_asset/resolve')
          .single;
      expect(contract.validate('ResolveAssetRequest', request.body), isEmpty);
    });

    test(
      'through the gateway an asset ref uses the asset route, a provider ref the provider route',
      () async {
        cloud.backend
          ..on(
            'POST /v1/playback/assets/$_asset/resolve',
            (_) => FakeReply(200, fixture('playback_asset_resolve_available')),
          )
          ..on(
            'POST /v1/playback/resolve',
            (_) => FakeReply(200, fixture('playback_resolve_no_asset')),
          );
        final gateway = OwlSonicSharedGateway(api);
        expect(
          await gateway.resolve(const ProviderRef.asset(_asset)),
          isNotNull,
        );
        expect(
          await gateway.resolve(const ProviderRef('youtube', 'abc')),
          isNull,
        );
        expect(cloud.backend.to('POST /v1/playback/resolve'), hasLength(1));
        expect(
          cloud.backend.to('POST /v1/playback/assets/$_asset/resolve'),
          hasLength(1),
        );
      },
    );

    test(
      'a refused asset (private Track id, revoked) is the same NOT_FOUND',
      () async {
        cloud.backend.on(
          'POST /v1/playback/assets/$_asset/resolve',
          (_) => FakeReply(200, fixture('playback_asset_resolve_no_asset')),
        );
        expect(
          await OwlSonicSharedGateway(
            api,
          ).resolve(const ProviderRef.asset(_asset)),
          isNull,
        );
      },
    );

    test('the asset marker can never collide with a real provider name', () {
      expect(
        RegExp(r'^[a-z0-9_]{2,32}$').hasMatch(ProviderRef.assetProvider),
        isFalse,
      );
    });
  });

  group('playing a shared asset', () {
    const playable = SharedPlayable.asset(
      assetId: _asset,
      title: 'Shared song',
      artists: ['A'],
      duration: Duration(seconds: 3),
    );

    test('its queue identity is the asset, never a Track row', () {
      final track = playable.toTrack();
      expect(track.id, 'shared:$_asset');
      expect(track.isSharedPlayable, isTrue);
      expect(track.sharedAssetRef!.assetId, _asset);
      expect(track.providerItemRef, isNull);
      expect(track.filePath, isNull);
      expect(track.isReadyToPlay, isTrue);
    });

    test('PlaybackResolver gives it a shared stream, not a file', () {
      final resolution = const PlaybackResolver(
        appDir: '/app',
        cloudEnabled: true,
        sharedEnabled: true,
      ).resolve(playable.toTrack());
      final p = (resolution as Resolved).playable;
      expect(p.kind, PlayableKind.sharedStream);
      expect(p.assetItem!.assetId, _asset);
      expect(p.providerItem, isNull);
    });

    test('a private Cloud Track id is not a shared asset id', () {
      expect(isSharedAssetId('018f2c3a-0000-7000-8000-0000000000a5'), isFalse);
      expect(isSharedAssetId('shared:'), isFalse);
      expect(isVirtualPlayableId('track-1'), isFalse);
    });

    test(
      'the launcher prepares an asset without a provider identity',
      () async {
        final db = AppDatabase(NativeDatabase.memory());
        addTearDown(db.close);
        final gateway = _Gateway((ref) async {
          expect(ref.isAsset, isTrue);
          return SharedStream(
            uri: Uri.parse('https://s3.test/a'),
            expiresAt: DateTime.now().add(const Duration(minutes: 5)),
          );
        });
        final launcher = SharedPlaybackLauncher(
          resolver: SharedSourceResolver(gateway: gateway)..setOwner('acc'),
          snapshots: SharedPlayableSnapshotStore(db),
        );
        final launch = await launcher.prepare(playable) as SharedReady;
        expect(launch.track.id, 'shared:$_asset');
        expect(await db.select(db.trackTable).get(), isEmpty);
      },
    );
  });

  group('queue persistence of shared assets', () {
    late AppDatabase db;
    late PlaybackSessionRepositoryImpl repo;
    late SharedPlayableSnapshotStore snapshots;
    var clock = DateTime.utc(2026, 10, 24, 12);

    setUp(() {
      clock = DateTime.utc(2026, 10, 24, 12);
      db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      repo = PlaybackSessionRepositoryImpl(db, clock: () => clock);
      snapshots = SharedPlayableSnapshotStore(db, now: () => clock);
    });

    PlaybackSession session(List<String> ids, {int current = 0}) =>
        PlaybackSession(
          queueTrackIds: ids,
          queueItemIds: [for (var i = 0; i < ids.length; i++) 's$i'],
          currentTrackId: ids[current],
          currentQueueItemId: 's$current',
          currentQueuePosition: current,
          position: const Duration(seconds: 12),
          shuffleEnabled: false,
          loopMode: PlaybackLoopMode.off,
          updatedAt: DateTime.utc(2026),
        );

    test(
      'shared and provider slots mix, repeat and restore with their kinds',
      () async {
        const id = 'shared:$_asset';
        await repo.replace(
          session([id, 'provider:youtube:abc', id], current: 2),
        );
        final loaded = (await repo.load())!;
        expect(loaded.queueTrackIds, [id, 'provider:youtube:abc', id]);
        expect(loaded.currentQueueItemId, 's2');
        expect(loaded.currentTrackId, id);
        final rows = await db.select(db.playbackQueueItemTable).get();
        expect(rows.map((r) => r.refKind).toSet(), {'shared', 'provider'});
        expect(
          rows.where((r) => r.refKind == 'shared').map((r) => r.refId).toSet(),
          {_asset},
        );
        expect(rows.every((r) => r.trackId == null), isTrue);
      },
    );

    test(
      'an asset snapshot round-trips and is collected only when unqueued',
      () async {
        const playable = SharedPlayable.asset(
          assetId: _asset,
          title: 'S',
          artists: ['A', 'B'],
        );
        await snapshots.save(playable);
        expect(
          (await snapshots.loadMany(['shared:$_asset'])).values.single,
          playable,
        );

        await repo.replace(session(['shared:$_asset']));
        clock = clock.add(const Duration(hours: 1));
        expect(await snapshots.collectGarbage(), 0, reason: 'still queued');

        await repo.clear();
        expect(await snapshots.collectGarbage(), 1);
      },
    );
  });

  group('streaming by asset id over real HTTP', () {
    late HttpServer server;
    late Uint8List body;
    final tokens = <String>{'good'};

    setUp(() async {
      body = Uint8List.fromList(List.generate(3000, (i) => (i * 5) % 256));
      tokens
        ..clear()
        ..add('good');
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final response = request.response;
        if (!tokens.contains(request.uri.queryParameters['sig'])) {
          response.statusCode = HttpStatus.forbidden;
          await response.close();
          return;
        }
        final m = RegExp(
          r'bytes=(\d+)-(\d*)',
        ).firstMatch(request.headers.value('range') ?? '');
        if (m == null) {
          response.add(body);
        } else {
          final from = int.parse(m.group(1)!);
          final to = m.group(2)!.isEmpty
              ? body.length - 1
              : int.parse(m.group(2)!);
          response.statusCode = HttpStatus.partialContent;
          response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $from-$to/${body.length}',
          );
          response.contentLength = to - from + 1;
          response.add(body.sublist(from, to + 1));
        }
        await response.close();
      });
    });
    tearDown(() => server.close(force: true));

    test(
      'seek by asset id; an expired URL is renewed through the ASSET route',
      () async {
        var calls = 0;
        final gateway = _Gateway((ref) async {
          expect(ref.isAsset, isTrue);
          return SharedStream(
            uri: Uri.parse(
              'http://127.0.0.1:${server.port}/a?sig=${calls++ == 0 ? 'old' : 'good'}',
            ),
            expiresAt: DateTime.now().add(const Duration(minutes: 15)),
          );
        });
        final resolver = SharedSourceResolver(gateway: gateway)
          ..setOwner('acc');
        final source =
            buildSharedStreamSource(
                  const SharedAssetRef(_asset),
                  ResolverSharedStreamLocator(resolver),
                )
                as SharedStreamAudioSource;

        final response = await source.request(500, 800);
        final out = BytesBuilder();
        await for (final c in response.stream) {
          out.add(c);
        }
        expect(out.toBytes(), body.sublist(500, 800));
        expect(calls, 2, reason: 'one lookup, one renewal after the 403');
      },
    );
  });
}

class _Gateway implements SharedAvailabilityGateway {
  _Gateway(this.answer);
  Future<SharedStream?> Function(ProviderRef ref) answer;
  @override
  Future<SharedStream?> resolve(ProviderRef ref) => answer(ref);
}
