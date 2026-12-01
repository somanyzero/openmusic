import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/domain/services/temporal_aligned_similarity.dart';
import 'package:owlsonic/layers/domain/services/vector_similarity.dart';
import 'package:path/path.dart' as p;

typedef _AbiVersionNative = ffi.Uint32 Function();
typedef _AbiVersionDart = int Function();

typedef _CosineNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Float> a,
      ffi.Pointer<ffi.Float> b,
      ffi.Size len,
      ffi.Pointer<ffi.Double> outCosine,
    );
typedef _CosineDart =
    int Function(
      ffi.Pointer<ffi.Float> a,
      ffi.Pointer<ffi.Float> b,
      int len,
      ffi.Pointer<ffi.Double> outCosine,
    );

typedef _TemporalDtwNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Float> a,
      ffi.Size aLen,
      ffi.Pointer<ffi.Float> b,
      ffi.Size bLen,
      ffi.Size dim,
      ffi.Pointer<ffi.Double> outRawDistance,
      ffi.Pointer<ffi.Double> outRankingScore,
    );
typedef _TemporalDtwDart =
    int Function(
      ffi.Pointer<ffi.Float> a,
      int aLen,
      ffi.Pointer<ffi.Float> b,
      int bLen,
      int dim,
      ffi.Pointer<ffi.Double> outRawDistance,
      ffi.Pointer<ffi.Double> outRankingScore,
    );

typedef _BatchScoreNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Float> profile,
      ffi.Pointer<ffi.Float> candidates,
      ffi.Size candidateCount,
      ffi.Size dim,
      ffi.Pointer<ffi.Double> outScores,
    );
typedef _BatchScoreDart =
    int Function(
      ffi.Pointer<ffi.Float> profile,
      ffi.Pointer<ffi.Float> candidates,
      int candidateCount,
      int dim,
      ffi.Pointer<ffi.Double> outScores,
    );

typedef _TwoPathsNative =
    ffi.Int32 Function(ffi.Pointer<Utf8> inputPath, ffi.Pointer<Utf8> outPath);
typedef _TwoPathsDart =
    int Function(ffi.Pointer<Utf8> inputPath, ffi.Pointer<Utf8> outPath);

typedef _WriteTagsNative =
    ffi.Int32 Function(
      ffi.Pointer<Utf8> audioPath,
      ffi.Pointer<Utf8> title,
      ffi.Pointer<Utf8> artist,
      ffi.Pointer<Utf8> album,
      ffi.Uint32 year,
      ffi.Pointer<Utf8> coverPath,
    );
typedef _WriteTagsDart =
    int Function(
      ffi.Pointer<Utf8> audioPath,
      ffi.Pointer<Utf8> title,
      ffi.Pointer<Utf8> artist,
      ffi.Pointer<Utf8> album,
      int year,
      ffi.Pointer<Utf8> coverPath,
    );

typedef _PcmPeaksNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Int16> samples,
      ffi.Size sampleCount,
      ffi.Size channels,
      ffi.Size bucketCount,
      ffi.Pointer<ffi.Float> outPeaks,
      ffi.Pointer<ffi.Double> outRmsDb,
      ffi.Pointer<ffi.Double> outPeakDb,
    );
typedef _PcmPeaksDart =
    int Function(
      ffi.Pointer<ffi.Int16> samples,
      int sampleCount,
      int channels,
      int bucketCount,
      ffi.Pointer<ffi.Float> outPeaks,
      ffi.Pointer<ffi.Double> outRmsDb,
      ffi.Pointer<ffi.Double> outPeakDb,
    );

class PcmLoudnessSummary {
  const PcmLoudnessSummary({
    required this.peaks,
    required this.rmsDb,
    required this.peakDb,
  });

  final Float32List peaks;
  final double rmsDb;
  final double peakDb;
}

/// Safe `dart:ffi` bridge to `libowlsonic_rs` (Rust SIMD Wave/DTW math,
/// zero-copy MP4->M4A audio extraction, `lofty` metadata/artwork tagging, and
/// PCM waveform/loudness DSP). Automatically falls back to pure Dart if the
/// native shared library is absent in a headless environment.
class OwlsonicNativeBridge implements VectorMathAccelerator {
  OwlsonicNativeBridge._(this._bindings);

  static const expectedAbiVersion = 1;

  static OwlsonicNativeBridge? _cached;

  static OwlsonicNativeBridge get instance => _cached ??= _load();

  /// Registers the Rust accelerator for domain services (`VectorSimilarity` and
  /// `TemporalDtwSimilarity`) if the native library is available on this host.
  static bool ensureInitialized() {
    final bridge = instance;
    if (bridge.isAvailable) {
      VectorSimilarity.accelerator = bridge;
      return true;
    }
    return false;
  }

  final _Bindings? _bindings;

  bool get isAvailable => _bindings != null;

  String? get loadedPath => _bindings?.libraryPath;

  static OwlsonicNativeBridge _load() {
    for (final candidate in _candidateLibraryPaths()) {
      try {
        final dylib = candidate == ':process:'
            ? ffi.DynamicLibrary.process()
            : ffi.DynamicLibrary.open(candidate);
        final abiVersion = dylib
            .lookupFunction<_AbiVersionNative, _AbiVersionDart>(
              'owlsonic_rust_abi_version',
            )();
        if (abiVersion != expectedAbiVersion) continue;
        final bindings = _Bindings(dylib, candidate);
        return OwlsonicNativeBridge._(bindings);
      } catch (_) {
        // Try next candidate path.
      }
    }
    return OwlsonicNativeBridge._(null);
  }

  static List<String> _candidateLibraryPaths() {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final cwd = Directory.current.path;
    if (Platform.isMacOS) {
      return <String>[
        p.normalize(p.join(exeDir, '..', 'Frameworks', 'libowlsonic_rs.dylib')),
        p.join(
          cwd,
          'native',
          'owlsonic_rs',
          'target',
          'release',
          'libowlsonic_rs.dylib',
        ),
        p.join(
          cwd,
          'native',
          'owlsonic_rs',
          'target',
          'debug',
          'libowlsonic_rs.dylib',
        ),
        'libowlsonic_rs.dylib',
      ];
    }
    if (Platform.isIOS) {
      return const <String>[':process:'];
    }
    if (Platform.isLinux || Platform.isAndroid) {
      return <String>[
        p.join(exeDir, 'lib', 'libowlsonic_rs.so'),
        p.join(
          cwd,
          'native',
          'owlsonic_rs',
          'target',
          'release',
          'libowlsonic_rs.so',
        ),
        'libowlsonic_rs.so',
      ];
    }
    if (Platform.isWindows) {
      return <String>[
        p.join(exeDir, 'owlsonic_rs.dll'),
        p.join(
          cwd,
          'native',
          'owlsonic_rs',
          'target',
          'release',
          'owlsonic_rs.dll',
        ),
        'owlsonic_rs.dll',
      ];
    }
    return const <String>[];
  }

  static void _copyIntoFloatPtr(
    List<double> source,
    ffi.Pointer<ffi.Float> dst,
    int offset,
  ) {
    final typed = dst.asTypedList(offset + source.length);
    if (source is Float32List) {
      typed.setRange(offset, offset + source.length, source);
      return;
    }
    for (var i = 0; i < source.length; i++) {
      typed[offset + i] = source[i];
    }
  }

  @override
  double? tryCosine(List<double> a, List<double> b) {
    final bindings = _bindings;
    if (bindings == null || a.isEmpty || a.length != b.length) return null;
    final len = a.length;
    return using((arena) {
      final aPtr = arena<ffi.Float>(len);
      final bPtr = arena<ffi.Float>(len);
      final outPtr = arena<ffi.Double>();
      _copyIntoFloatPtr(a, aPtr, 0);
      _copyIntoFloatPtr(b, bPtr, 0);
      final code = bindings.cosine(aPtr, bPtr, len, outPtr);
      if (code == 0) return outPtr.value;
      if (code == -2) {
        throw ArgumentError('Vectors must contain finite values');
      }
      // If float32 conversion underflowed tiny subnormal f64 test inputs to 0,
      // return null so `VectorSimilarity.cosinePure` handles f64 precision.
      return null;
    });
  }

  @override
  TemporalSimilarityScore? tryTemporalDtw(
    List<List<double>> a,
    List<List<double>> b,
    int dimensions,
  ) {
    final bindings = _bindings;
    if (bindings == null || a.isEmpty || b.isEmpty || dimensions <= 0) {
      return null;
    }
    final aLen = a.length;
    final bLen = b.length;
    final aTotal = aLen * dimensions;
    final bTotal = bLen * dimensions;
    return using((arena) {
      final aPtr = arena<ffi.Float>(aTotal);
      final bPtr = arena<ffi.Float>(bTotal);
      for (var i = 0; i < aLen; i++) {
        if (a[i].length != dimensions) return null;
        _copyIntoFloatPtr(a[i], aPtr, i * dimensions);
      }
      for (var j = 0; j < bLen; j++) {
        if (b[j].length != dimensions) return null;
        _copyIntoFloatPtr(b[j], bPtr, j * dimensions);
      }
      final outDist = arena<ffi.Double>();
      final outRank = arena<ffi.Double>();
      final code = bindings.temporalDtw(
        aPtr,
        aLen,
        bPtr,
        bLen,
        dimensions,
        outDist,
        outRank,
      );
      if (code == 0) {
        return TemporalSimilarityScore(
          rawDistance: outDist.value,
          rankingScore: outRank.value,
        );
      }
      if (code == -2) {
        throw ArgumentError('Vectors must contain finite values');
      }
      return null;
    });
  }

  @override
  List<double>? tryScoreCandidatesBatch(
    List<double> profile,
    List<List<double>> candidates,
    int dimensions,
  ) {
    final bindings = _bindings;
    if (bindings == null || profile.length != dimensions || dimensions <= 0) {
      return null;
    }
    if (candidates.isEmpty) return const <double>[];
    final count = candidates.length;
    return using((arena) {
      final profPtr = arena<ffi.Float>(dimensions);
      _copyIntoFloatPtr(profile, profPtr, 0);
      final candPtr = arena<ffi.Float>(count * dimensions);
      for (var i = 0; i < count; i++) {
        if (candidates[i].length != dimensions) return null;
        _copyIntoFloatPtr(candidates[i], candPtr, i * dimensions);
      }
      final outPtr = arena<ffi.Double>(count);
      final code = bindings.batchScore(
        profPtr,
        candPtr,
        count,
        dimensions,
        outPtr,
      );
      if (code != 0) return null;
      return Float64List.fromList(outPtr.asTypedList(count));
    });
  }

  /// Extracts the pure `AAC` (`soun`) track from an MP4 container (`itag=18`)
  /// into a faststart `.m4a` file on a worker isolate without invoking FFmpeg.
  Future<bool> extractMp4Audio({
    required String inputPath,
    required String outputPath,
  }) async {
    if (!isAvailable) return false;
    try {
      return await Isolate.run(
        () => instance._extractMp4AudioSync(inputPath, outputPath),
      );
    } catch (error, stackTrace) {
      await AppLogger.warning(
        'Rust MP4->M4A remux failed; falling back to FFmpeg.',
        operation: 'owlsonic.rust.mp4_remux',
        error: error,
        stackTrace: stackTrace,
      );
      return false;
    }
  }

  bool _extractMp4AudioSync(String inputPath, String outputPath) {
    final bindings = _bindings;
    if (bindings == null) return false;
    return using((arena) {
      final inUtf8 = inputPath.toNativeUtf8(allocator: arena);
      final outUtf8 = outputPath.toNativeUtf8(allocator: arena);
      return bindings.mp4ExtractAudio(inUtf8, outUtf8) == 0;
    });
  }

  /// Writes audio tags and optional cover art (`JPEG`/`PNG`) on a worker isolate
  /// via Rust `lofty` without invoking FFmpeg.
  Future<bool> writeAudioTags({
    required String audioPath,
    String? title,
    String? artist,
    String? album,
    int? year,
    String? coverPath,
  }) async {
    if (!isAvailable) return false;
    try {
      return await Isolate.run(
        () => instance._writeAudioTagsSync(
          audioPath: audioPath,
          title: title,
          artist: artist,
          album: album,
          year: year,
          coverPath: coverPath,
        ),
      );
    } catch (_) {
      return false;
    }
  }

  bool _writeAudioTagsSync({
    required String audioPath,
    String? title,
    String? artist,
    String? album,
    int? year,
    String? coverPath,
  }) {
    final bindings = _bindings;
    if (bindings == null) return false;
    return using((arena) {
      ffi.Pointer<Utf8> optStr(String? s) => s == null || s.trim().isEmpty
          ? ffi.nullptr
          : s.toNativeUtf8(allocator: arena);
      return bindings.writeTags(
            audioPath.toNativeUtf8(allocator: arena),
            optStr(title),
            optStr(artist),
            optStr(album),
            year != null && year > 0 ? year : 0,
            optStr(coverPath),
          ) ==
          0;
    });
  }

  /// Extracts embedded cover art from an audio file directly to `outputPath`
  /// on a worker isolate via Rust `lofty` without invoking FFmpeg.
  Future<bool> extractEmbeddedArtwork({
    required String audioPath,
    required String outputPath,
  }) async {
    if (!isAvailable) return false;
    try {
      return await Isolate.run(
        () => instance._extractEmbeddedArtworkSync(audioPath, outputPath),
      );
    } catch (_) {
      return false;
    }
  }

  bool _extractEmbeddedArtworkSync(String audioPath, String outputPath) {
    final bindings = _bindings;
    if (bindings == null) return false;
    return using((arena) {
      final inUtf8 = audioPath.toNativeUtf8(allocator: arena);
      final outUtf8 = outputPath.toNativeUtf8(allocator: arena);
      return bindings.extractArtwork(inUtf8, outUtf8) == 0;
    });
  }

  /// Computes normalized `[0..1]` waveform peaks and RMS/peak loudness in dBFS
  /// for interleaved 16-bit PCM samples.
  PcmLoudnessSummary? computePcmPeaksAndRms(
    Int16List samples, {
    int channels = 2,
    int bucketCount = 64,
  }) {
    final bindings = _bindings;
    if (bindings == null || channels <= 0 || bucketCount <= 0) return null;
    return using((arena) {
      final samplesPtr = samples.isEmpty
          ? ffi.nullptr
          : arena<ffi.Int16>(samples.length);
      if (samples.isNotEmpty) {
        samplesPtr.asTypedList(samples.length).setAll(0, samples);
      }
      final peaksPtr = arena<ffi.Float>(bucketCount);
      final rmsPtr = arena<ffi.Double>();
      final peakPtr = arena<ffi.Double>();
      final code = bindings.pcmPeaks(
        samplesPtr,
        samples.length,
        channels,
        bucketCount,
        peaksPtr,
        rmsPtr,
        peakPtr,
      );
      if (code != 0) return null;
      return PcmLoudnessSummary(
        peaks: Float32List.fromList(peaksPtr.asTypedList(bucketCount)),
        rmsDb: rmsPtr.value,
        peakDb: peakPtr.value,
      );
    });
  }
}

class _Bindings {
  _Bindings(ffi.DynamicLibrary dylib, this.libraryPath)
    : cosine = dylib.lookupFunction<_CosineNative, _CosineDart>(
        'owlsonic_cosine_f32',
      ),
      temporalDtw = dylib.lookupFunction<_TemporalDtwNative, _TemporalDtwDart>(
        'owlsonic_temporal_dtw_f32',
      ),
      batchScore = dylib.lookupFunction<_BatchScoreNative, _BatchScoreDart>(
        'owlsonic_score_candidates_batch_f32',
      ),
      mp4ExtractAudio = dylib.lookupFunction<_TwoPathsNative, _TwoPathsDart>(
        'owlsonic_mp4_extract_audio',
      ),
      writeTags = dylib.lookupFunction<_WriteTagsNative, _WriteTagsDart>(
        'owlsonic_write_tags',
      ),
      extractArtwork = dylib.lookupFunction<_TwoPathsNative, _TwoPathsDart>(
        'owlsonic_extract_artwork',
      ),
      pcmPeaks = dylib.lookupFunction<_PcmPeaksNative, _PcmPeaksDart>(
        'owlsonic_compute_pcm_i16_peaks_and_rms',
      );

  final String libraryPath;
  final _CosineDart cosine;
  final _TemporalDtwDart temporalDtw;
  final _BatchScoreDart batchScore;
  final _TwoPathsDart mp4ExtractAudio;
  final _WriteTagsDart writeTags;
  final _TwoPathsDart extractArtwork;
  final _PcmPeaksDart pcmPeaks;
}
