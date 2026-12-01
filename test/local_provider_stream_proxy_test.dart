import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/audio_player/local_provider_stream_proxy.dart';
import 'package:owlsonic/core/services/audio_player/ranged_provider_audio_source.dart';
import 'package:owlsonic/core/services/playback/catalog_preview_candidates.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';

class _FakeResolver implements ProviderStreamResolver {
  _FakeResolver(this._handle);
  final ProviderStreamHandle? _handle;

  @override
  Future<ProviderStreamHandle?> acquire(String providerTrackId) async =>
      _handle;
}

void main() {
  test(
    'LocalProviderStreamProxy serves SoundCloud HLS .m3u8 and YouTube ranged .mp4 with HEAD and GET support',
    () async {
      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => upstream.close(force: true));

      final sampleBytes = List<int>.generate(4096, (i) => i % 251);
      upstream.listen((req) async {
        final range = req.headers.value(HttpHeaders.rangeHeader);
        final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range ?? '');
        final start = int.parse(m!.group(1)!);
        final end = int.parse(m.group(2)!);
        final slice = sampleBytes.sublist(start, end + 1);
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/${sampleBytes.length}',
        );
        req.response.contentLength = slice.length;
        req.response.add(slice);
        await req.response.close();
      });

      final cache = ProviderStreamCache();
      const sampleM3u8 =
          '#EXTM3U\n#EXT-X-VERSION:7\n#EXTINF:10.0,\nhttps://cdn.example.com/seg0.m4s\n';
      final scResolver = _FakeResolver(
        ProviderStreamHandle.hls(
          url: Uri.parse('https://cdn.example.com/playlist.m3u8'),
          hlsPlaylistBody: sampleM3u8,
        ),
      );
      final ytResolver = _FakeResolver(
        ProviderStreamHandle(
          url: Uri.http(
            '${InternetAddress.loopbackIPv4.address}:${upstream.port}',
            '/videoplayback',
          ),
          totalBytes: sampleBytes.length,
          mimeType: 'video/mp4',
        ),
      );

      await cache.acquire(scResolver, '826729990');
      await cache.acquire(ytResolver, 'diIFhc_Kzng');

      final proxy = LocalProviderStreamProxy(
        resolvers: {'soundcloud': scResolver, 'youtube': ytResolver},
        cache: cache,
      );
      addTearDown(proxy.close);
      expect(await proxy.ensureStarted(), isTrue);

      final hlsUri = proxy.uriFor('soundcloud', '826729990')!;
      expect(hlsUri.path, endsWith('/playlist.m3u8'));

      final mp4Uri = proxy.uriFor('youtube', 'diIFhc_Kzng')!;
      expect(mp4Uri.path, endsWith('/track.mp4'));

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      // 1. HLS GET returns valid m3u8 with Apple HLS content-type.
      final hlsReq = await client.getUrl(hlsUri);
      final hlsResp = await hlsReq.close();
      expect(hlsResp.statusCode, HttpStatus.ok);
      expect(
        hlsResp.headers.contentType?.mimeType,
        'application/vnd.apple.mpegurl',
      );
      final hlsBody = await utf8.decoder.bind(hlsResp).join();
      expect(hlsBody, sampleM3u8);

      // 2. MP4 HEAD probe (like AVURLAsset preflight) succeeds without hanging.
      final headReq = await client.openUrl('HEAD', mp4Uri);
      headReq.headers.set(HttpHeaders.rangeHeader, 'bytes=0-1');
      final headResp = await headReq.close();
      await headResp.drain<void>();
      expect(headResp.statusCode, HttpStatus.partialContent);
      expect(headResp.headers.value(HttpHeaders.acceptRangesHeader), 'bytes');
      expect(
        headResp.headers.value(HttpHeaders.contentRangeHeader),
        'bytes 0-1/4096',
      );

      // 3. MP4 ranged GET streams exact byte slice.
      final getReq = await client.getUrl(mp4Uri);
      getReq.headers.set(HttpHeaders.rangeHeader, 'bytes=100-299');
      final getResp = await getReq.close();
      expect(getResp.statusCode, HttpStatus.partialContent);
      final received = <int>[];
      await for (final chunk in getResp) {
        received.addAll(chunk);
      }
      expect(received, sampleBytes.sublist(100, 300));
    },
  );

  test(
    'rankPreviewCandidates includes YouTube candidate even after 30 SoundCloud items and penalizes slowed/karaoke noise',
    () {
      final scItems = List<TrackPreview>.generate(
        30,
        (i) => TrackPreview(
          id: 'sc-$i',
          title: i == 0 ? 'Nikes (Slowed + Reverb)' : 'Random Track $i',
          artist: 'Some Uploader',
          duration: const Duration(seconds: 380),
          source: SourceType.soundcloud,
          originalUrl: 'https://soundcloud.com/u/t$i',
          urlFile: '',
        ),
      );
      const ytOfficial = TrackPreview(
        id: 'diIFhc_Kzng',
        title: 'Frank Ocean - Nikes',
        artist: 'Blonded',
        duration: Duration(seconds: 314),
        source: SourceType.youtube,
        originalUrl: 'https://youtube.com/watch?v=diIFhc_Kzng',
        urlFile: '',
      );

      final ranked = rankPreviewCandidates(
        [...scItems, ytOfficial],
        title: 'Nikes',
        artist: 'Frank Ocean',
        duration: const Duration(seconds: 314),
      );

      expect(ranked, isNotEmpty);
      expect(ranked.first.id, 'diIFhc_Kzng');
      expect(ranked.first.source, SourceType.youtube);
    },
  );
}
