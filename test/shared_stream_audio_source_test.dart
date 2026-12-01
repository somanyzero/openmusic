import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/audio_player/cloud_stream_audio_source.dart';
import 'package:owlsonic/core/services/cloud/cloud_playback_source.dart';

/// A loopback HTTP server that serves [body] with real Range semantics
/// (206 + Content-Range) and rejects any token not in [validTokens].
class _Storage {
  _Storage(this.body);
  final Uint8List body;
  final validTokens = <String>{'t1'};
  final requests = <({String token, String? range})>[];
  late final HttpServer server;

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final token = request.uri.queryParameters['sig'] ?? '';
      final range = request.headers.value(HttpHeaders.rangeHeader);
      requests.add((token: token, range: range));
      final response = request.response;
      if (!validTokens.contains(token)) {
        response.statusCode = HttpStatus.forbidden;
        await response.close();
        return;
      }
      response.headers.contentType = ContentType('audio', 'mp4');
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      final match = range == null
          ? null
          : RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
      if (match == null) {
        response.statusCode = HttpStatus.ok;
        response.contentLength = body.length;
        response.add(body);
      } else {
        final from = int.parse(match.group(1)!);
        final to = match.group(2)!.isEmpty
            ? body.length - 1
            : int.parse(match.group(2)!);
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
  }

  Uri url(String token) => Uri.parse(
    'http://${server.address.host}:${server.port}/audio/x.m4a?sig=$token',
  );
  Future<void> stop() => server.close(force: true);
}

void main() {
  late _Storage storage;
  late Uint8List body;

  setUp(() async {
    body = Uint8List.fromList(List.generate(10000, (i) => i % 256));
    storage = _Storage(body);
    await storage.start();
  });
  tearDown(() => storage.stop());

  Future<Uint8List> bytesOf(Stream<List<int>> stream) async {
    final out = BytesBuilder();
    await for (final chunk in stream) {
      out.add(chunk);
    }
    return out.toBytes();
  }

  test('seek reads the exact byte range with 206 and Content-Range', () async {
    final source = SharedStreamAudioSource(
      currentUri: () async => storage.url('t1'),
      renewUri: () async => null,
    );

    final response = await source.request(1000, 1500);

    expect(response.offset, 1000);
    expect(response.sourceLength, body.length);
    expect(response.contentType, 'audio/mp4');
    expect(await bytesOf(response.stream), body.sublist(1000, 1500));
    expect(storage.requests.single.range, 'bytes=1000-1499');
  });

  test('a full read without range returns the whole object', () async {
    final source = SharedStreamAudioSource(
      currentUri: () async => storage.url('t1'),
      renewUri: () async => null,
    );
    final response = await source.request();
    expect(await bytesOf(response.stream), body);
  });

  test('an expired URL (403) is renewed once and the read continues', () async {
    storage.validTokens.add('t2');
    var renewals = 0;
    final source = SharedStreamAudioSource(
      currentUri: () async => storage.url('expired'),
      renewUri: () async {
        renewals++;
        return storage.url('t2');
      },
    );

    final response = await source.request(10, 20);

    expect(renewals, 1);
    expect(await bytesOf(response.stream), body.sublist(10, 20));
    expect(storage.requests.map((r) => r.token), ['expired', 't2']);
  });

  test('a renewed URL that is rejected again fails, no renewal loop', () async {
    var renewals = 0;
    final source = SharedStreamAudioSource(
      currentUri: () async => storage.url('expired'),
      renewUri: () async {
        renewals++;
        return storage.url('also-bad');
      },
    );

    await expectLater(
      source.request(0, 10),
      throwsA(isA<PlaybackUnavailable>()),
    );
    expect(renewals, 1);
  });

  test('an asset that is gone (renew returns null) is unavailable', () async {
    final source = SharedStreamAudioSource(
      currentUri: () async => storage.url('expired'),
      renewUri: () async => null,
    );
    await expectLater(
      source.request(),
      throwsA(
        isA<PlaybackUnavailable>().having(
          (e) => e.reason,
          'reason',
          'cloud_rejected',
        ),
      ),
    );
  });

  test('no current URL is unavailable without any request', () async {
    final source = SharedStreamAudioSource(
      currentUri: () async => null,
      renewUri: () async => null,
    );
    await expectLater(source.request(), throwsA(isA<PlaybackUnavailable>()));
    expect(storage.requests, isEmpty);
  });
}
