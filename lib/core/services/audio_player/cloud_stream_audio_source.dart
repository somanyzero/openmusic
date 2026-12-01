// StreamAudioSource is marked experimental in just_audio 0.10 but is the
// supported way to feed lazily resolved bytes through its local proxy (all
// platforms, including media_kit on Windows/Linux).
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:just_audio/just_audio.dart';
import 'package:owlsonic/core/services/cloud/cloud_playback_source.dart';
import 'package:path/path.dart' as p;

/// Lazily resolved audio of an OwlSonic cloud track.
///
/// Every byte-range request applies the playback priority: the local file
/// (original or managed copy) when it exists, otherwise a backend signed URL
/// from `POST /v1/library/{id}/playback`. URLs live only in memory; a rejected
/// or expired one is re-acquired once per request.
class CloudStreamAudioSource extends StreamAudioSource {
  CloudStreamAudioSource({
    required this.trackId,
    required this.localPath,
    required CloudPlaybackSourceSelector selector,
    HttpClient? httpClient,
    this.responseTimeout = const Duration(seconds: 20),
    super.tag,
  }) : _selector = selector,
       _http = httpClient ?? _sharedHttp;

  /// One client for all cloud tracks: a client per source would keep its own
  /// idle sockets alive for the whole queue. The timeouts make a stalled
  /// network fail instead of hanging playback.
  static final HttpClient _sharedHttp = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..idleTimeout = const Duration(minutes: 2)
    ..maxConnectionsPerHost = 6;

  /// Longest wait for the response headers after connecting. The body is not
  /// time-limited: the player legitimately pauses reading it.
  final Duration responseTimeout;

  final String trackId;
  final String? localPath;
  final CloudPlaybackSourceSelector _selector;
  final HttpClient _http;

  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    final source = await _selector.resolve(
      localPath: localPath,
      cloudTrackId: trackId,
    );
    return switch (source) {
      LocalPlaybackSource(:final path) => _file(
        path,
        start,
        end,
        allowRemoteFallback: true,
      ),
      RemotePlaybackSource() => _remote(source.uri, start, end, retry: true),
    };
  }

  Future<StreamAudioResponse> _file(
    String path,
    int? start,
    int? end, {
    required bool allowRemoteFallback,
  }) async {
    final file = File(path);
    final int length;
    try {
      if (!await file.exists()) {
        if (allowRemoteFallback) return await _fallbackToRemote(start, end);
        throw const PlaybackUnavailable('no_local_file');
      }
      length = await file.length();
      if (length <= 0) {
        if (allowRemoteFallback) return await _fallbackToRemote(start, end);
        throw const PlaybackUnavailable('no_local_file');
      }
    } on FileSystemException {
      if (allowRemoteFallback) return _fallbackToRemote(start, end);
      throw const PlaybackUnavailable('no_local_file');
    }
    final from = start ?? 0;
    final to = math.min(end ?? length, length);
    if (from < 0 || from >= length || to <= from) {
      throw const PlaybackUnavailable('bad_range');
    }
    return StreamAudioResponse(
      rangeRequestsSupported: true,
      sourceLength: length,
      contentLength: to - from,
      offset: from,
      stream: allowRemoteFallback
          ? _readFileWithFallback(file, from, to)
          : file.openRead(from, to),
      contentType: _mimeFor(path),
    );
  }

  Stream<List<int>> _readFileWithFallback(File file, int from, int to) async* {
    var offset = from;
    try {
      await for (final chunk in file.openRead(from, to)) {
        offset += chunk.length;
        yield chunk;
      }
    } on FileSystemException {
      if (offset >= to) return;
      final fallback = await _fallbackToRemote(offset, to);
      yield* fallback.stream;
    }
  }

  Future<StreamAudioResponse> _fallbackToRemote(int? start, int? end) async {
    final next = await _selector.resolve(cloudTrackId: trackId);
    return switch (next) {
      RemotePlaybackSource(:final uri) => _remote(uri, start, end, retry: true),
      LocalPlaybackSource(:final path) => _file(
        path,
        start,
        end,
        allowRemoteFallback: false,
      ),
    };
  }

  Future<StreamAudioResponse> _remote(
    Uri uri,
    int? start,
    int? end, {
    required bool retry,
  }) => fetchRanged(
    _http,
    uri,
    start,
    end,
    responseTimeout: responseTimeout,
    // Expired or rejected signed URL: fetch a fresh one exactly once.
    renew: retry
        ? () async {
            _selector.reportRemoteFailure(trackId);
            final next = await _selector.resolve(cloudTrackId: trackId);
            return next is RemotePlaybackSource ? next.uri : null;
          }
        : null,
    onRejectedAuth: () => _selector.reportRemoteFailure(trackId),
  );

  /// One ranged GET shared by every remote audio source. A 401/403/404 asks
  /// [renew] for a fresh URL once; any other non-2xx status is
  /// [PlaybackUnavailable]. Bodies are streamed, never buffered.
  static Future<StreamAudioResponse> fetchRanged(
    HttpClient http,
    Uri uri,
    int? start,
    int? end, {
    required Duration responseTimeout,
    Future<Uri?> Function()? renew,
    void Function()? onRejectedAuth,
  }) async {
    final from = start ?? 0;
    if (from < 0 || (end != null && end <= from)) {
      throw const PlaybackUnavailable('bad_range');
    }
    final request = await http
        .getUrl(uri)
        .timeout(
          responseTimeout,
          onTimeout: () => throw const PlaybackUnavailable('timeout'),
        );
    if (start != null || end != null) {
      request.headers.set(
        HttpHeaders.rangeHeader,
        'bytes=$from-${end == null ? '' : end - 1}',
      );
    }
    final response = await request.close().timeout(
      responseTimeout,
      onTimeout: () {
        _abort(request);
        throw const PlaybackUnavailable('timeout');
      },
    );
    final status = response.statusCode;
    if ((status == 401 || status == 403 || status == 404) && renew != null) {
      await _drainBounded(request, response);
      final next = await renew();
      if (next != null) {
        return fetchRanged(
          http,
          next,
          start,
          end,
          responseTimeout: responseTimeout,
          onRejectedAuth: onRejectedAuth,
        );
      }
      throw const PlaybackUnavailable('cloud_rejected');
    }
    if (status != HttpStatus.ok && status != HttpStatus.partialContent) {
      await _drainBounded(request, response);
      if (status == 401 || status == 403) onRejectedAuth?.call();
      throw PlaybackUnavailable('http_$status');
    }
    final partial = status == HttpStatus.partialContent;
    if (!partial && start != null && start > 0) {
      _abort(request, response);
      throw const PlaybackUnavailable('range_not_supported');
    }
    return StreamAudioResponse(
      rangeRequestsSupported: true,
      sourceLength: partial ? _totalFromContentRange(response) : null,
      contentLength: response.contentLength < 0 ? null : response.contentLength,
      offset: partial ? from : null,
      stream: response,
      contentType: response.headers.contentType?.mimeType ?? _mimeFor(uri.path),
    );
  }

  static Future<void> _drainBounded(
    HttpClientRequest request,
    HttpClientResponse response,
  ) async {
    try {
      await response.drain<void>().timeout(
        const Duration(seconds: 5),
        onTimeout: () => _abort(request, response),
      );
    } on Object {
      _abort(request, response);
    }
  }

  static void _abort(
    HttpClientRequest request, [
    HttpClientResponse? response,
  ]) {
    try {
      request.abort();
    } on Object {
      // Request may already be closed or mocked.
    }
    if (response != null) {
      unawaited(
        response
            .detachSocket()
            .then((socket) => socket.destroy())
            .catchError((Object _) {}),
      );
    }
  }

  static int? _totalFromContentRange(HttpClientResponse response) {
    final value = response.headers.value(HttpHeaders.contentRangeHeader);
    final total = value?.split('/').last;
    return total == null ? null : int.tryParse(total);
  }

  static String _mimeFor(String path) =>
      switch (p.extension(path).toLowerCase()) {
        '.flac' => 'audio/flac',
        '.m4a' || '.mp4' || '.aac' => 'audio/mp4',
        '.wav' => 'audio/wav',
        '.ogg' || '.oga' || '.opus' => 'audio/ogg',
        _ => 'audio/mpeg',
      };
}

/// A verified OwlSonic shared stream of one provider identity. Same ranged
/// GET, seek and one-shot URL renewal as [CloudStreamAudioSource], but the URL
/// comes from the shared resolver and is never persisted.
class SharedStreamAudioSource extends StreamAudioSource {
  SharedStreamAudioSource({
    required this.currentUri,
    required this.renewUri,
    this.renewRejectedUri,
    HttpClient? httpClient,
    this.responseTimeout = const Duration(seconds: 20),
    super.tag,
  }) : _http = httpClient ?? CloudStreamAudioSource._sharedHttp;

  /// The URL to read now (an unexpired one from the resolver).
  final Future<Uri?> Function() currentUri;

  /// Called after a 401/403/404: forget the rejected URL and return a fresh
  /// one, or null when the asset is no longer available.
  final Future<Uri?> Function() renewUri;

  /// Optional URL-aware renewal callback so concurrent 403s do not evict a
  /// freshly renewed URL.
  final Future<Uri?> Function(Uri rejectedUrl)? renewRejectedUri;
  final Duration responseTimeout;
  final HttpClient _http;

  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    final uri = await currentUri();
    if (uri == null) throw const PlaybackUnavailable('shared_unavailable');
    return CloudStreamAudioSource.fetchRanged(
      _http,
      uri,
      start,
      end,
      responseTimeout: responseTimeout,
      renew: () =>
          renewRejectedUri != null ? renewRejectedUri!(uri) : renewUri(),
    );
  }
}
