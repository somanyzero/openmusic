// StreamAudioResponse is experimental in just_audio 0.10, like the sources.
// ignore_for_file: experimental_member_use

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart' show StreamAudioResponse;
import 'package:owlsonic/core/services/audio_player/cloud_stream_audio_source.dart';
import 'package:owlsonic/core/services/audio_player/shared_stream_source_factory.dart';
import 'package:owlsonic/core/services/cloud/cloud_playback_source.dart';
import 'package:owlsonic/core/services/playback/playback_resolver.dart';
import 'package:owlsonic/core/services/playback/shared_source_resolver.dart';
import 'package:owlsonic/layers/domain/entities/playable_ref.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';

class _Gateway implements SharedAvailabilityGateway {
  _Gateway(this.answer);
  Future<SharedStream?> Function(ProviderRef ref) answer;
  final asked = <ProviderRef>[];
  @override
  Future<SharedStream?> resolve(ProviderRef ref) {
    asked.add(ref);
    return answer(ref);
  }
}

void main() {
  late HttpServer server;
  late Uint8List body;
  final hits = <String>[];
  var revoked = false;

  setUp(() async {
    hits.clear();
    revoked = false;
    body = Uint8List.fromList(List.generate(4000, (i) => i % 256));
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final token = request.uri.queryParameters['sig'] ?? '';
      hits.add('${request.uri.path}?$token ${request.headers.value('range')}');
      final response = request.response;
      if (revoked || token == 'stale') {
        response.statusCode = HttpStatus.forbidden;
        await response.close();
        return;
      }
      final range = RegExp(
        r'bytes=(\d+)-(\d*)',
      ).firstMatch(request.headers.value('range') ?? '');
      response.headers.contentType = ContentType('audio', 'mp4');
      if (range == null) {
        response.contentLength = body.length;
        response.add(body);
      } else {
        final from = int.parse(range.group(1)!);
        final to = range.group(2)!.isEmpty
            ? body.length - 1
            : int.parse(range.group(2)!);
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

  Uri url(String sig) =>
      Uri.parse('http://127.0.0.1:${server.port}/a.m4a?sig=$sig');

  group('PlaybackResolver', () {
    final item = const SharedPlayable(
      provider: 'youtube',
      providerTrackId: 'abc',
      title: 'T',
    ).toTrack();

    test('a provider item resolves to a shared stream, never to a file', () {
      final resolution = const PlaybackResolver(
        appDir: '/app',
        cloudEnabled: true,
        sharedEnabled: true,
      ).resolve(item);
      final playable = (resolution as Resolved).playable;
      expect(playable.kind, PlayableKind.sharedStream);
      expect(playable.providerItem!.id, 'youtube:abc');
      expect(playable.localPath, isNull);
    });

    test('without a shared locator it is unplayable (no invented file)', () {
      final resolution = const PlaybackResolver(
        appDir: '/app',
        cloudEnabled: true,
      ).resolve(item);
      expect(
        (resolution as Unplayable).reason,
        UnplayableReason.sharedPlaybackUnavailable,
      );
    });

    test('ordinary local and cloud tracks resolve exactly as before', () {
      const resolver = PlaybackResolver(
        appDir: '/app',
        cloudEnabled: true,
        sharedEnabled: true,
      );
      Track track(SourceType type, {String? file}) => Track(
        id: 'x',
        title: 't',
        artists: const [],
        duration: Duration.zero,
        source: Source(type: type, originalUrl: ''),
        addedAt: DateTime.utc(2026),
        filePath: file,
      );
      expect(
        ((resolver.resolve(track(SourceType.localFile, file: 'a.mp3'))
                as Resolved)
            .playable
            .kind),
        PlayableKind.localFile,
      );
      expect(
        ((resolver.resolve(track(SourceType.owlsonic)) as Resolved)
            .playable
            .kind),
        PlayableKind.cloudLazy,
      );
    });
  });

  group('shared stream source', () {
    final ref = ProviderItemRef.of('youtube', 'abc');

    SharedSourceResolver resolverFor(_Gateway gateway) =>
        SharedSourceResolver(gateway: gateway)..setOwner('acc');

    Future<Uint8List> read(StreamAudioResponse r) async {
      final out = BytesBuilder();
      await for (final c in r.stream) {
        out.add(c);
      }
      return out.toBytes();
    }

    test('seeks with real ranges through the resolver-provided URL', () async {
      final gateway = _Gateway(
        (_) async => SharedStream(
          uri: url('good'),
          expiresAt: DateTime.now().add(const Duration(minutes: 15)),
        ),
      );
      final source =
          buildSharedStreamSource(
                ref,
                ResolverSharedStreamLocator(resolverFor(gateway)),
              )
              as SharedStreamAudioSource;

      final response = await source.request(1000, 1200);

      expect(await read(response), body.sublist(1000, 1200));
      expect(gateway.asked, hasLength(1));
      // A second range (a seek) reuses the cached URL: no second lookup.
      await read(await source.request(3000, 3100));
      expect(gateway.asked, hasLength(1));
    });

    test('a rejected URL is renewed through a fresh lookup, once', () async {
      var calls = 0;
      final gateway = _Gateway(
        (_) async => SharedStream(
          uri: url(calls++ == 0 ? 'stale' : 'good'),
          expiresAt: DateTime.now().add(const Duration(minutes: 15)),
        ),
      );
      final source =
          buildSharedStreamSource(
                ref,
                ResolverSharedStreamLocator(resolverFor(gateway)),
              )
              as SharedStreamAudioSource;

      final response = await source.request(0, 10);

      expect(await read(response), body.sublist(0, 10));
      expect(gateway.asked, hasLength(2));
      expect(hits.map((h) => h.split(' ').first), [
        '/a.m4a?stale',
        '/a.m4a?good',
      ]);
    });

    test(
      'after revocation the lookup says "not available": playback fails, no loop',
      () async {
        var revokedAnswer = false;
        final gateway = _Gateway(
          (_) async => revokedAnswer
              ? null
              : SharedStream(
                  uri: url('good'),
                  expiresAt: DateTime.now().add(const Duration(minutes: 15)),
                ),
        );
        final source =
            buildSharedStreamSource(
                  ref,
                  ResolverSharedStreamLocator(resolverFor(gateway)),
                )
                as SharedStreamAudioSource;
        await read(await source.request(0, 10));

        revoked = true; // storage now rejects the old URL
        revokedAnswer = true; // and the backend no longer resolves it
        await expectLater(
          source.request(10, 20),
          throwsA(isA<PlaybackUnavailable>()),
        );
      },
    );

    test('no verified stream at all: unavailable, nothing fetched', () async {
      final source =
          buildSharedStreamSource(
                ref,
                ResolverSharedStreamLocator(
                  resolverFor(_Gateway((_) async => null)),
                ),
              )
              as SharedStreamAudioSource;
      await expectLater(source.request(), throwsA(isA<PlaybackUnavailable>()));
      expect(hits, isEmpty);
    });

    test('signed out (no owner): the locator never asks the backend', () async {
      final gateway = _Gateway((_) async => null);
      final resolver = SharedSourceResolver(gateway: gateway); // no owner
      final source =
          buildSharedStreamSource(ref, ResolverSharedStreamLocator(resolver))
              as SharedStreamAudioSource;
      await expectLater(source.request(), throwsA(isA<PlaybackUnavailable>()));
      expect(gateway.asked, isEmpty);
    });
  });
}
