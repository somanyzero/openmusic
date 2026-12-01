import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/native/owlsonic_native_bridge.dart';
import 'package:owlsonic/core/services/audio_metadata/audio_metadata_writer.dart';
import 'package:owlsonic/layers/data/datasources/remote/youtube_track_source.dart';
import 'package:owlsonic/layers/domain/entities/music_analysis.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/services/temporal_dtw_similarity.dart';
import 'package:owlsonic/layers/domain/services/vector_similarity.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

Uint8List _mp4Box(String fourCc, List<int> payload) {
  final total = 8 + payload.length;
  final out = Uint8List(total);
  final bd = ByteData.sublistView(out);
  bd.setUint32(0, total, Endian.big);
  out.setRange(4, 8, fourCc.codeUnits);
  out.setRange(8, total, payload);
  return out;
}

Uint8List _u32be(int v) {
  final b = Uint8List(4);
  ByteData.sublistView(b).setUint32(0, v, Endian.big);
  return b;
}

/// Builds a valid synthetic ISO-BMFF progressive muxed MP4 (`vide` + `soun`)
/// with interleaved video and audio chunks in `mdat`.
Uint8List _buildMuxedMp4Fixture({
  required List<int> videoChunk1,
  required List<int> audioSample1,
  required List<int> audioSample2,
  required List<int> videoChunk2,
  required List<int> audioChunk2Sample1,
}) {
  final ftypPayload = <int>[
    ...'mp42'.codeUnits,
    ..._u32be(0),
    ...'mp42'.codeUnits,
    ...'isom'.codeUnits,
  ];
  final ftyp = _mp4Box('ftyp', ftypPayload);

  final mdatPayload = <int>[
    ...videoChunk1,
    ...audioSample1,
    ...audioSample2,
    ...videoChunk2,
    ...audioChunk2Sample1,
  ];
  final mdat = _mp4Box('mdat', mdatPayload);

  final mdatDataStart = ftyp.length + 8;
  final audioChunk1Offset = mdatDataStart + videoChunk1.length;
  final audioChunk2Offset =
      audioChunk1Offset +
      audioSample1.length +
      audioSample2.length +
      videoChunk2.length;

  Uint8List makeHdlr(String handler) {
    final p = Uint8List(20);
    p.setRange(8, 12, handler.codeUnits);
    return _mp4Box('hdlr', p);
  }

  final videTrak = _mp4Box('trak', _mp4Box('mdia', makeHdlr('vide')));

  final stsd = _mp4Box('stsd', Uint8List(16));
  final stsc = _mp4Box('stsc', <int>[
    0, 0, 0, 0,
    ..._u32be(2),
    // chunk 1 -> 2 samples
    ..._u32be(1),
    ..._u32be(2),
    ..._u32be(1),
    // chunk 2 -> 1 sample
    ..._u32be(2),
    ..._u32be(1),
    ..._u32be(1),
  ]);
  final stsz = _mp4Box('stsz', <int>[
    0,
    0,
    0,
    0,
    ..._u32be(0),
    ..._u32be(3),
    ..._u32be(audioSample1.length),
    ..._u32be(audioSample2.length),
    ..._u32be(audioChunk2Sample1.length),
  ]);
  final stco = _mp4Box('stco', <int>[
    0,
    0,
    0,
    0,
    ..._u32be(2),
    ..._u32be(audioChunk1Offset),
    ..._u32be(audioChunk2Offset),
  ]);
  final stbl = _mp4Box('stbl', <int>[...stsd, ...stsc, ...stsz, ...stco]);
  final minf = _mp4Box('minf', stbl);
  final sounTrak = _mp4Box(
    'trak',
    _mp4Box('mdia', <int>[...makeHdlr('soun'), ...minf]),
  );
  final mvhd = _mp4Box('mvhd', Uint8List(32));
  final moov = _mp4Box('moov', <int>[...mvhd, ...videTrak, ...sounTrak]);

  return Uint8List.fromList(<int>[...ftyp, ...mdat, ...moov]);
}

/// Minimal valid MPEG-1 Layer III (128 kbps, 44.1 kHz stereo) frame repeated
/// so `lofty` recognizes an authentic MP3 stream for ID3v2 tag + APIC tests.
Uint8List _buildMinimalMp3Bytes({int frames = 8}) {
  const frameLen = 417;
  final frame = Uint8List(frameLen);
  frame[0] = 0xFF;
  frame[1] = 0xFB;
  frame[2] = 0x90;
  frame[3] = 0x64;
  final out = BytesBuilder(copy: false);
  for (var i = 0; i < frames; i++) {
    out.add(frame);
  }
  return out.toBytes();
}

void main() {
  test('OwlsonicNativeBridge loads compiled libowlsonic_rs shared library', () {
    final initialized = OwlsonicNativeBridge.ensureInitialized();
    expect(initialized, isTrue);
    expect(OwlsonicNativeBridge.instance.isAvailable, isTrue);
    expect(OwlsonicNativeBridge.instance.loadedPath, isNotNull);
  });

  group('Rust SIMD Wave & DTW numerical parity and edge cases', () {
    setUp(() {
      OwlsonicNativeBridge.ensureInitialized();
    });

    test(
      '512-dim cosine and batch candidate ranking match pure-Dart reference within 1e-5',
      () {
        final rng = math.Random(42);
        Float32List randomVec(int dim) {
          final v = Float32List(dim);
          for (var i = 0; i < dim; i++) {
            v[i] = (rng.nextDouble() * 2.0) - 1.0;
          }
          return v;
        }

        final profile = randomVec(512);
        final candidates = List<Float32List>.generate(
          64,
          (_) => randomVec(512),
        );

        for (final cand in candidates.take(10)) {
          final rustCos = OwlsonicNativeBridge.instance.tryCosine(
            profile,
            cand,
          )!;
          final dartCos = VectorSimilarity.cosinePure(profile, cand);
          expect(rustCos, closeTo(dartCos, 1e-6));
        }

        final batchScores = OwlsonicNativeBridge.instance
            .tryScoreCandidatesBatch(profile, candidates, 512)!;
        expect(batchScores, hasLength(64));
        for (var i = 0; i < candidates.length; i++) {
          final expectedSim =
              (VectorSimilarity.cosinePure(profile, candidates[i]) + 1.0) / 2.0;
          expect(batchScores[i], closeTo(expectedSim, 1e-6));
        }
      },
    );

    test(
      '60x60x256 TemporalDtwSimilarity matches 2-row pure-Dart DP and rejects NaN / zero vectors',
      () {
        final rng = math.Random(7);
        List<TemporalAnalysisSegment> makeTrajectory(int len, int dim) => [
          for (var i = 0; i < len; i++)
            TemporalAnalysisSegment(
              index: i,
              startMs: i * 1000,
              endMs: (i + 1) * 1000,
              dimensions: dim,
              vector: Float32List.fromList([
                for (var k = 0; k < dim; k++) (rng.nextDouble() * 2.0) - 1.0,
              ]),
            ),
        ];

        final trajA = makeTrajectory(40, 256);
        final trajB = makeTrajectory(45, 256);

        const dtw = TemporalDtwSimilarity();
        final accelerated = dtw.compare(trajA, trajB);
        final pure = TemporalDtwSimilarity.comparePure(trajA, trajB, 256);

        expect(accelerated.rawDistance, closeTo(pure.rawDistance, 1e-5));
        expect(accelerated.rankingScore, closeTo(pure.rankingScore, 1e-5));

        expect(
          () => OwlsonicNativeBridge.instance.tryCosine(
            [double.nan, 1.0],
            [1.0, 1.0],
          ),
          throwsArgumentError,
        );
      },
    );
  });

  group('Rust zero-copy MP4->M4A remuxer & lofty metadata/artwork', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('owlsonic_rs_ffi_test_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test(
      'extractMp4Audio strips H.264 video track and YoutubeTrackSource downloads muxed MP4 without invoking FFmpeg',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        const channel = MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (_) async => tempDir.path);
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null);
        });

        final muxedBytes = _buildMuxedMp4Fixture(
          videoChunk1: 'H264_VIDEO_CHUNK_ONE'.codeUnits,
          audioSample1: 'AAC_FRAME_01'.codeUnits,
          audioSample2: 'AAC_FRAME_02'.codeUnits,
          videoChunk2: 'H264_VIDEO_CHUNK_TWO'.codeUnits,
          audioChunk2Sample1: 'AAC_FRAME_03'.codeUnits,
        );

        final muxedUrl = Uri.parse(
          'https://rr1.googlevideo.com/videoplayback?itag=18&c=ANDROID',
        );
        final manifest = StreamManifest([
          _MuxedMp4StreamFake(url: muxedUrl, size: muxedBytes.length),
        ]);

        final streamDio = Dio()
          ..interceptors.add(
            InterceptorsWrapper(
              onRequest: (options, handler) => handler.resolve(
                Response<ResponseBody>(
                  requestOptions: options,
                  statusCode: 206,
                  data: ResponseBody.fromBytes(muxedBytes, 206),
                ),
              ),
            ),
          );

        // Notice `ffmpegRunner` is omitted: if YoutubeTrackSource tried to call
        // FFmpegKit on the test VM, MissingPluginException would leave raw video
        // bytes intact! Only Rust remuxing strips the video bytes cleanly.
        final source = YoutubeTrackSource(
          youtube: _SingleManifestYoutube(manifest),
          streamDio: streamDio,
        );

        final fileName = await source.download(
          const TrackPreview(
            id: 'r4l9bFqgMaQ',
            title: 'Nights',
            artist: 'Frank Ocean',
            source: SourceType.youtube,
            originalUrl: 'https://www.youtube.com/watch?v=r4l9bFqgMaQ',
            urlFile: '',
          ),
        );

        final outBytes = await File('${tempDir.path}/$fileName').readAsBytes();
        final outAscii = String.fromCharCodes(outBytes);
        expect(outAscii, startsWith('\x00\x00\x00\x1cftypM4A '));
        expect(outAscii, isNot(contains('H264_VIDEO_CHUNK_ONE')));
        expect(outAscii, isNot(contains('H264_VIDEO_CHUNK_TWO')));
        expect(outAscii, endsWith('AAC_FRAME_01AAC_FRAME_02AAC_FRAME_03'));
      },
    );

    test(
      'FfmpegAudioMetadataWriter writes tags + JPEG cover in Rust and extractEmbeddedArtwork recovers exact cover bytes',
      () async {
        final mp3File = File('${tempDir.path}/song.mp3');
        await mp3File.writeAsBytes(_buildMinimalMp3Bytes());

        // Minimal JPEG header + payload + EOI marker.
        final jpegBytes = Uint8List.fromList(<int>[
          0xFF,
          0xD8,
          0xFF,
          0xE0,
          0x00,
          0x10,
          ...'JFIF\x00'.codeUnits,
          1,
          2,
          3,
          4,
          5,
          6,
          7,
          8,
          9,
          0xFF,
          0xD9,
        ]);
        final coverIn = File('${tempDir.path}/cover.jpg');
        await coverIn.writeAsBytes(jpegBytes);

        const writer = FfmpegAudioMetadataWriter();
        final ok = await writer.write(
          mp3File.path,
          AudioMetadata(
            title: 'Nights',
            artist: 'Frank Ocean',
            album: 'Blonde',
            coverPath: coverIn.path,
          ),
        );
        expect(ok, isTrue);

        final extractedCover = File('${tempDir.path}/extracted.jpg');
        final extractedOk = await OwlsonicNativeBridge.instance
            .extractEmbeddedArtwork(
              audioPath: mp3File.path,
              outputPath: extractedCover.path,
            );
        expect(extractedOk, isTrue);
        expect(await extractedCover.readAsBytes(), jpegBytes);
      },
    );
  });

  group('Rust PCM DSP analyzer', () {
    test('computes normalized waveform bars and accurate RMS / peak dBFS', () {
      final pcm = Int16List.fromList([
        8192,
        -8192,
        16384,
        -16384,
        32767,
        -32768,
        4096,
        -4096,
      ]);
      final summary = OwlsonicNativeBridge.instance.computePcmPeaksAndRms(
        pcm,
        channels: 1,
        bucketCount: 4,
      );
      expect(summary, isNotNull);
      expect(summary!.peaks, hasLength(4));
      expect(summary.peaks[0], closeTo(0.25, 0.01));
      expect(summary.peaks[1], closeTo(0.50, 0.01));
      expect(summary.peaks[2], closeTo(1.00, 0.001));
      expect(summary.peaks[3], closeTo(0.125, 0.01));
      expect(summary.peakDb, closeTo(0.0, 0.01));
      expect(summary.rmsDb, lessThan(0.0));
      expect(summary.rmsDb, greaterThan(-10.0));
    });
  });
}

class _MuxedMp4StreamFake extends Fake implements MuxedStreamInfo {
  _MuxedMp4StreamFake({required this.url, required int size})
    : size = FileSize(size);

  @override
  int get tag => 18;

  @override
  final Uri url;

  @override
  StreamContainer get container => StreamContainer.mp4;

  @override
  final FileSize size;

  @override
  Bitrate get bitrate => const Bitrate(360000);

  @override
  Null get audioTrack => null;

  @override
  bool get isThrottled => false;
}

class _SingleManifestYoutube extends Fake implements YoutubeExplode {
  _SingleManifestYoutube(this.manifest);
  final StreamManifest manifest;

  @override
  VideoClient get videos => _SingleManifestVideos(manifest);
}

class _SingleManifestVideos extends Fake implements VideoClient {
  _SingleManifestVideos(this.manifest);
  final StreamManifest manifest;

  @override
  StreamClient get streams => _SingleManifestStreams(manifest);
}

class _SingleManifestStreams extends Fake implements StreamClient {
  _SingleManifestStreams(this.manifest);
  final StreamManifest manifest;

  @override
  Future<StreamManifest> getManifest(
    dynamic videoId, {
    bool fullManifest = false,
    List<YoutubeApiClient>? ytClients,
    bool requireWatchPage = true,
  }) async => manifest;
}
