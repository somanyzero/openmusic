// ignore_for_file: experimental_member_use

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/audio_player/ranged_provider_audio_source.dart';
import 'package:owlsonic/core/services/cloud/cloud_playback_source.dart';

/// A controlled stand-in for a provider's media server: ranges through a
/// header or a `range=` parameter, an optional hard cap per request (like the
/// ~10 MB throttle), URLs that expire, and a server that ignores ranges.
class _Provider {
  _Provider(this.body);
  final Uint8List body;
  late HttpServer server;
  final hits = <String>[];
  final valid = <String>{'t1'};
  int maxPerRequest = 1 << 30;
  bool ignoreRanges = false;

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final token = request.uri.queryParameters['sig'] ?? '';
      final response = request.response;
      final param = request.uri.queryParameters['range'];
      final header = request.headers.value(HttpHeaders.rangeHeader);
      hits.add('$token ${param ?? header}');
      if (!valid.contains(token)) {
        response.statusCode = HttpStatus.forbidden;
        await response.close();
        return;
      }
      int? from, to;
      final m = RegExp(r'(\d+)-(\d+)').firstMatch(param ?? header ?? '');
      if (m != null && !ignoreRanges) {
        from = int.parse(m.group(1)!);
        to = int.parse(m.group(2)!);
        if (to - from + 1 > maxPerRequest) to = from + maxPerRequest - 1;
        response.statusCode = param != null ? 200 : HttpStatus.partialContent;
        response.contentLength = to - from + 1;
        response.add(body.sublist(from, to + 1));
      } else {
        response.add(body);
      }
      await response.close();
    });
  }

  Uri url(String sig) =>
      Uri.parse('http://127.0.0.1:${server.port}/a?sig=$sig');
  Future<void> stop() => server.close(force: true);
}

class _Resolver implements ProviderStreamResolver {
  _Resolver(this.make);
  ProviderStreamHandle? Function(int call) make;
  int calls = 0;
  @override
  Future<ProviderStreamHandle?> acquire(String id) async => make(calls++);
}

void main() {
  late _Provider provider;
  late Uint8List body;

  setUp(() async {
    body = Uint8List.fromList(List.generate(50000, (i) => (i * 13) % 256));
    provider = _Provider(body);
    await provider.start();
  });
  tearDown(() => provider.stop());

  Future<Uint8List> bytes(Stream<List<int>> s) async {
    final out = BytesBuilder();
    await for (final c in s) {
      out.add(c);
    }
    return out.toBytes();
  }

  ProviderStreamHandle handle(String sig, ProviderRangeStyle style) =>
      ProviderStreamHandle(
        url: provider.url(sig),
        totalBytes: body.length,
        mimeType: 'audio/mp4',
        rangeStyle: style,
      );

  for (final style in ProviderRangeStyle.values) {
    group('range style: ${style.name}', () {
      test('a seek reads exactly the asked bytes, in bounded pieces', () async {
        provider.maxPerRequest = 4000;
        final source = RangedProviderAudioSource(
          providerTrackId: 'x',
          resolver: _Resolver((_) => handle('t1', style)),
          chunkBytes: 4000,
        );
        final response = await source.request(10000, 22000);
        expect(response.offset, 10000);
        expect(response.sourceLength, body.length);
        expect(response.contentLength, 12000);
        expect(await bytes(response.stream), body.sublist(10000, 22000));
        expect(provider.hits.length, 3, reason: '12000 bytes / 4000 per piece');
      });

      test('a full read from the start streams the whole file', () async {
        final source = RangedProviderAudioSource(
          providerTrackId: 'x',
          resolver: _Resolver((_) => handle('t1', style)),
          chunkBytes: 16384,
        );
        expect(await bytes((await source.request()).stream), body);
      });

      test('a rejected URL is re-acquired once and the read goes on', () async {
        final resolver = _Resolver(
          (call) => handle(call == 0 ? 'stale' : 't1', style),
        );
        final source = RangedProviderAudioSource(
          providerTrackId: 'x',
          resolver: resolver,
          chunkBytes: 5000,
        );
        final response = await source.request(0, 9000);
        expect(await bytes(response.stream), body.sublist(0, 9000));
        expect(resolver.calls, 2);
      });
    });
  }

  test('a URL rejected again after re-acquiring fails; no loop', () async {
    final resolver = _Resolver(
      (_) => handle('stale', ProviderRangeStyle.header),
    );
    final source = RangedProviderAudioSource(
      providerTrackId: 'x',
      resolver: resolver,
    );
    await expectLater(
      source.request(0, 10),
      throwsA(isA<PlaybackUnavailable>()),
    );
    expect(resolver.calls, 2);
  });

  test(
    'no usable stream (null handle): unavailable, nothing fetched',
    () async {
      final source = RangedProviderAudioSource(
        providerTrackId: 'x',
        resolver: _Resolver((_) => null),
      );
      await expectLater(source.request(), throwsA(isA<PlaybackUnavailable>()));
      expect(provider.hits, isEmpty);
    },
  );

  test(
    'a server that ignores ranges is rejected before buffering the whole file',
    () async {
      provider.ignoreRanges = true;
      final source = RangedProviderAudioSource(
        providerTrackId: 'x',
        resolver: _Resolver((_) => handle('t1', ProviderRangeStyle.header)),
        chunkBytes: 30000,
      );
      await expectLater(
        source.request(100, 600),
        throwsA(
          isA<PlaybackUnavailable>().having(
            (error) => error.reason,
            'reason',
            'range_not_supported',
          ),
        ),
      );
    },
  );

  test('out-of-range requests are refused', () async {
    final source = RangedProviderAudioSource(
      providerTrackId: 'x',
      resolver: _Resolver((_) => handle('t1', ProviderRangeStyle.header)),
    );
    await expectLater(
      source.request(body.length, body.length + 5),
      throwsA(isA<PlaybackUnavailable>()),
    );
    await expectLater(
      source.request(20, 10),
      throwsA(isA<PlaybackUnavailable>()),
    );
  });

  test('the handle never prints its URL', () {
    expect(
      handle('secret', ProviderRangeStyle.header).toString(),
      isNot(contains('secret')),
    );
  });

  group('chooseDirectStream', () {
    OfferedAudioStream s(
      int bitrate, {
      bool mp4 = true,
      bool header = true,
      int bytes = 1000,
    }) => OfferedAudioStream(
      url: Uri.parse('https://media.example/$bitrate?x=1'),
      totalBytes: bytes,
      isMp4Audio: mp4,
      bitrate: bitrate,
      usesRangeHeader: header,
    );

    test('picks the best MP4 audio and keeps its range style', () {
      final chosen = chooseDirectStream([
        s(48, header: false),
        s(128),
        s(256, mp4: false),
      ])!;
      expect(chosen.url.path, '/128');
      expect(chosen.rangeStyle, ProviderRangeStyle.header);
      expect(chosen.mimeType, 'audio/mp4');
      expect(
        chooseDirectStream([s(48, header: false)])!.rangeStyle,
        ProviderRangeStyle.queryParameter,
      );
    });

    test('only WebM/Opus or unknown sizes: download-first stays', () {
      expect(chooseDirectStream([s(160, mp4: false)]), isNull);
      expect(chooseDirectStream([s(128, bytes: 0)]), isNull);
      expect(chooseDirectStream(const []), isNull);
    });
  });
}
