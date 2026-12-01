import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_client.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/layers/data/datasources/remote/owlsonic/owlsonic_json.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_models.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_upload.dart';
import 'package:owlsonic/layers/domain/repositories/cloud_repositories.dart';
import 'package:path/path.dart' as p;

/// Track upload client supporting Spec 022 scalable ingestion (`POST /v1/tracks/preflight`
/// zero-upload deduplication + `/v1/tracks/upload-sessions` direct-to-S3 presigned `PUT`
/// + async worker polling) with automatic `404` fallback to multipart `POST /v1/tracks`.
class OwlSonicTrackUploadRepository implements CloudTrackUploadRepository {
  OwlSonicTrackUploadRepository(
    this._client, {
    Dio? storageHttp,
    this.enableScalableUpload = false,
    this.pollInterval = const Duration(seconds: 1),
    this.maxPollAttempts = 180,
  }) : _storageHttp =
           storageHttp ??
           Dio(
             BaseOptions(
               connectTimeout: const Duration(seconds: 15),
               sendTimeout: const Duration(minutes: 10),
               receiveTimeout: const Duration(seconds: 30),
             ),
           );

  final OwlSonicApiClient _client;
  final Dio _storageHttp;
  final bool enableScalableUpload;
  final Duration pollInterval;
  final int maxPollAttempts;
  bool _scalableAvailable = true;

  static Future<({String sha256, int size})> _hashAndSize(
    String filePath,
  ) => Isolate.run(() => _hashAndSizeIsolate(filePath));

  static Future<({String sha256, int size})> _hashAndSizeIsolate(
    String filePath,
  ) async {
    final file = File(filePath);
    if (!await file.exists()) {
      throw const OwlSonicApiException(
        kind: OwlSonicApiErrorKind.network,
        code: 'file_missing',
        message: 'Local audio file is missing',
        retryable: false,
      );
    }
    final size = await file.length();
    final digest = await sha256.bind(file.openRead()).first;
    return (sha256: digest.toString(), size: size);
  }

  static String _deriveSessionKey(String baseKey) {
    const suffix = ':s';
    if (baseKey.length + suffix.length <= 128) return '$baseKey$suffix';
    return '${baseKey.substring(0, 128 - suffix.length)}$suffix';
  }

  @override
  Future<CloudTrack> upload(
    CloudUploadRequest request, {
    void Function(int sent, int total)? onProgress,
    Future<void>? cancelled,
  }) async {
    final cancelToken = CancelToken();
    cancelled?.then((_) => cancelToken.cancel());

    if (enableScalableUpload && _scalableAvailable) {
      try {
        return await _uploadScalable(
          request,
          cancelToken: cancelToken,
          onProgress: onProgress,
        );
      } on OwlSonicApiException catch (error) {
        if (error.statusCode == 404 && error.code == 'NOT_FOUND') {
          // Server has TRACK_PRESIGNED_UPLOAD_ENABLED off: fall back to multipart.
          _scalableAvailable = false;
        } else {
          rethrow;
        }
      }
    }

    return _uploadMultipart(
      request,
      cancelToken: cancelToken,
      onProgress: onProgress,
    );
  }

  Future<CloudTrack> _uploadScalable(
    CloudUploadRequest request, {
    required CancelToken cancelToken,
    void Function(int sent, int total)? onProgress,
  }) async {
    final audioInfo = await _hashAndSize(request.audioPath);
    final artworkPath = request.artworkPath;
    final artworkInfo = artworkPath != null && await File(artworkPath).exists()
        ? await _hashAndSize(artworkPath)
        : null;

    // 1. Zero-upload preflight deduplication check
    final preflight = await _client.postJson(
      '/v1/tracks/preflight',
      headers: {'Idempotency-Key': request.idempotencyKey},
      body: {
        'manifest': request.manifest.toJson(),
        'audio_sha256': audioInfo.sha256,
        if (artworkInfo != null) 'artwork_sha256': artworkInfo.sha256,
      },
      cancelToken: cancelToken,
    );
    if (preflight['status'] == 'completed' && preflight['track'] is Map) {
      final total = audioInfo.size + (artworkInfo?.size ?? 0);
      onProgress?.call(total, total);
      return OwlSonicJson.track(
        Map<String, dynamic>.from(preflight['track'] as Map),
      );
    }

    // 2. Create direct-to-S3 quarantine (`staging/`) upload session
    var session = await _client.postJson(
      '/v1/tracks/upload-sessions',
      headers: {'Idempotency-Key': _deriveSessionKey(request.idempotencyKey)},
      body: {
        'manifest': request.manifest.toJson(),
        'audio_sha256': audioInfo.sha256,
        'audio_size_bytes': audioInfo.size,
        if (artworkInfo != null) ...{
          'artwork_sha256': artworkInfo.sha256,
          'artwork_size_bytes': artworkInfo.size,
        },
      },
      cancelToken: cancelToken,
    );

    final sessionId = Uri.encodeComponent(session['id'] as String);
    final totalBytes = audioInfo.size + (artworkInfo?.size ?? 0);

    if (session['state'] == 'created') {
      final audioTarget = session['audio_upload'] as Map?;
      if (audioTarget != null) {
        await _putToPresignedUrl(
          url: audioTarget['url'] as String,
          headers: _stringHeaders(audioTarget['headers']),
          filePath: request.audioPath,
          length: audioInfo.size,
          cancelToken: cancelToken,
          onSendProgress: (sent, _) => onProgress?.call(sent, totalBytes),
        );
      }
      final artTarget = session['artwork_upload'] as Map?;
      if (artTarget != null && artworkPath != null && artworkInfo != null) {
        await _putToPresignedUrl(
          url: artTarget['url'] as String,
          headers: _stringHeaders(artTarget['headers']),
          filePath: artworkPath,
          length: artworkInfo.size,
          cancelToken: cancelToken,
          onSendProgress: (sent, _) =>
              onProgress?.call(audioInfo.size + sent, totalBytes),
        );
      }
      session = await _client.postJson(
        '/v1/tracks/upload-sessions/$sessionId/complete',
        body: const <String, Object?>{},
        cancelToken: cancelToken,
      );
    }

    // 3. Poll async worker completion
    for (var attempt = 0; attempt < maxPollAttempts; attempt++) {
      final state = session['state'] as String?;
      if (state == 'completed' && session['track'] is Map) {
        return OwlSonicJson.track(
          Map<String, dynamic>.from(session['track'] as Map),
        );
      }
      if (state == 'rejected' || state == 'expired') {
        final rejectCode =
            (session['reject_code'] as String?) ??
            (state == 'expired' ? 'SESSION_EXPIRED' : 'SANITIZATION_FAILED');
        throw OwlSonicApiException(
          kind: OwlSonicApiErrorKind.server,
          statusCode: 422,
          code: rejectCode,
          message: 'Track upload session $state ($rejectCode)',
          retryable: state == 'expired',
        );
      }
      if (pollInterval > Duration.zero) {
        await Future<void>.delayed(pollInterval);
      }
      session = await _client.getJson(
        '/v1/tracks/upload-sessions/$sessionId',
        cancelToken: cancelToken,
      );
    }

    throw const OwlSonicApiException(
      kind: OwlSonicApiErrorKind.network,
      code: 'INGESTION_IN_PROGRESS',
      message: 'Timed out waiting for background track processing',
      retryable: true,
    );
  }

  Future<void> _putToPresignedUrl({
    required String url,
    required Map<String, String> headers,
    required String filePath,
    required int length,
    required CancelToken cancelToken,
    void Function(int sent, int total)? onSendProgress,
  }) async {
    try {
      await _storageHttp.putUri<void>(
        Uri.parse(url),
        data: File(filePath).openRead(),
        options: Options(
          headers: {...headers, Headers.contentLengthHeader: length},
          contentType: headers['Content-Type'] ?? 'application/octet-stream',
          responseType: ResponseType.plain,
        ),
        cancelToken: cancelToken,
        onSendProgress: onSendProgress,
      );
    } on DioException catch (error) {
      throw OwlSonicApiException(
        kind: error.type == DioExceptionType.cancel
            ? OwlSonicApiErrorKind.cancelled
            : OwlSonicApiErrorKind.network,
        statusCode: error.response?.statusCode,
        code: 'STORAGE_UNAVAILABLE',
        message: 'Failed to upload staged audio to object storage',
        retryable: error.type != DioExceptionType.cancel,
      );
    }
  }

  static Map<String, String> _stringHeaders(Object? raw) {
    if (raw is! Map) return const {'Content-Type': 'application/octet-stream'};
    return {for (final entry in raw.entries) '${entry.key}': '${entry.value}'};
  }

  Future<CloudTrack> _uploadMultipart(
    CloudUploadRequest request, {
    required CancelToken cancelToken,
    void Function(int sent, int total)? onProgress,
  }) async {
    final json = await _client.postMultipart(
      '/v1/tracks',
      buildForm: () => buildForm(request),
      headers: {'Idempotency-Key': request.idempotencyKey},
      onSendProgress: onProgress,
      cancelToken: cancelToken,
    );
    return OwlSonicJson.track(json);
  }

  static Future<FormData> buildForm(CloudUploadRequest request) async {
    final artwork = request.artworkPath;
    return FormData.fromMap({
      'manifest': MultipartFile.fromString(
        jsonEncode(request.manifest.toJson()),
        filename: 'manifest.json',
        contentType: DioMediaType('application', 'json'),
      ),
      'audio': await MultipartFile.fromFile(
        request.audioPath,
        filename: p.basename(request.audioPath),
        contentType: mediaTypeFor(request.audioPath),
      ),
      if (artwork != null)
        'artwork': await MultipartFile.fromFile(
          artwork,
          filename: p.basename(artwork),
          contentType: mediaTypeFor(artwork),
        ),
    });
  }

  static DioMediaType mediaTypeFor(String path) =>
      switch (p.extension(path).toLowerCase()) {
        '.mp3' => DioMediaType('audio', 'mpeg'),
        '.flac' => DioMediaType('audio', 'flac'),
        '.m4a' || '.mp4' || '.aac' => DioMediaType('audio', 'mp4'),
        '.wav' => DioMediaType('audio', 'wav'),
        '.ogg' || '.oga' || '.opus' => DioMediaType('audio', 'ogg'),
        '.jpg' || '.jpeg' => DioMediaType('image', 'jpeg'),
        '.png' => DioMediaType('image', 'png'),
        '.webp' => DioMediaType('image', 'webp'),
        _ => DioMediaType('application', 'octet-stream'),
      };
}
