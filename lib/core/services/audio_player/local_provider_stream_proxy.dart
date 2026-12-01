// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:owlsonic/core/services/audio_player/ranged_provider_audio_source.dart';

/// Local `127.0.0.1` HTTP proxy for unsaved provider streams (`youtube`,
/// `soundcloud`).
///
/// Unlike `just_audio`'s experimental `StreamAudioSource` proxy (`/id/0` with
/// no file extension and no `HEAD` handler, which causes Apple `AVURLAsset` on
/// macOS/iOS to fail with `-11828 Cannot Open`), this proxy:
/// 1. Serves explicit file extensions (`.mp4`, `.m4a`, `.mp3`, `.m3u8`) so
///    `AVURLAsset`, `ExoPlayer`, and `media_kit` always detect the container;
/// 2. Answers both `HEAD` and `GET` requests cleanly;
/// 3. Serves SoundCloud VOD HLS playlists (`/hls/.../playlist.m3u8`) as well as
///    chunked HTTP Range streams (`/range/.../track.mp4`) with automatic token
///    renewal via [RangedProviderAudioSource].
class LocalProviderStreamProxy {
  LocalProviderStreamProxy({
    required Map<String, ProviderStreamResolver> resolvers,
    ProviderStreamCache? cache,
    HttpClient? httpClient,
  }) : _resolvers = resolvers,
       _cache = cache ?? ProviderStreamCache.shared,
       _httpClient = httpClient;

  final Map<String, ProviderStreamResolver> _resolvers;
  final ProviderStreamCache _cache;
  final HttpClient? _httpClient;

  HttpServer? _server;
  Future<bool>? _starting;
  bool _closed = false;
  final Map<String, RangedProviderAudioSource> _rangeSources = {};

  bool get isRunning => _server != null;
  int? get port => _server?.port;

  Future<bool> ensureStarted() {
    if (_closed) return Future.value(false);
    if (_server != null) return Future.value(true);
    return _starting ??= _start().whenComplete(() => _starting = null);
  }

  Future<bool> _start() async {
    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      if (_closed) {
        await server.close(force: true);
        return false;
      }
      _server = server;
      server.listen(
        _handleRequest,
        onError: (Object _, StackTrace _) {},
        cancelOnError: false,
      );
      return true;
    } on Object {
      return false;
    }
  }

  Uri? uriFor(String provider, String providerTrackId) {
    final server = _server;
    if (server == null) return null;
    final resolver = _resolvers[provider];
    if (resolver == null) return null;

    final encProvider = Uri.encodeComponent(provider);
    final encId = Uri.encodeComponent(providerTrackId);
    final host = '${InternetAddress.loopbackIPv4.address}:${server.port}';

    final peeked = _cache.peek(resolver, providerTrackId);
    if (peeked == null) {
      return Uri.http(host, '/auto/$encProvider/$encId');
    }
    if (peeked.isHls) {
      return Uri.http(host, '/hls/$encProvider/$encId/playlist.m3u8');
    }
    final ext = _extensionForMime(peeked.mimeType);
    return Uri.http(host, '/range/$encProvider/$encId/track.$ext');
  }

  static String _extensionForMime(String mimeType) {
    final lower = mimeType.toLowerCase();
    if (lower.contains('mpegurl') || lower.contains('m3u8')) return 'm3u8';
    if (lower.contains('mpeg') || lower.contains('mp3')) return 'mp3';
    if (lower.startsWith('video/mp4')) return 'mp4';
    return 'm4a';
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final method = request.method.toUpperCase();
    if (method != 'GET' && method != 'HEAD') {
      request.response.statusCode = HttpStatus.methodNotAllowed;
      await request.response.close();
      return;
    }

    final segs = request.uri.pathSegments;
    if (segs.length < 3) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }

    final mode = segs[0];
    final provider = Uri.decodeComponent(segs[1]);
    final trackId = Uri.decodeComponent(segs[2]);
    final resolver = _resolvers[provider];
    if (resolver == null) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }

    try {
      if (mode == 'auto') {
        await _handleAutoRedirect(request, provider, trackId, resolver);
      } else if (mode == 'hls') {
        await _handleHls(request, method == 'HEAD', trackId, resolver);
      } else if (mode == 'range') {
        await _handleRange(
          request,
          method == 'HEAD',
          provider,
          trackId,
          resolver,
        );
      } else {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      }
    } on Object {
      try {
        request.response.statusCode = HttpStatus.badGateway;
        await request.response.close();
      } on Object {
        // Client already disconnected before error status could be flushed.
      }
    }
  }

  Future<void> _handleAutoRedirect(
    HttpRequest request,
    String provider,
    String trackId,
    ProviderStreamResolver resolver,
  ) async {
    final handle = await _cache.acquire(resolver, trackId);
    if (handle == null) {
      request.response.statusCode = HttpStatus.badGateway;
      await request.response.close();
      return;
    }
    final encProvider = Uri.encodeComponent(provider);
    final encId = Uri.encodeComponent(trackId);
    final targetPath = handle.isHls
        ? '/hls/$encProvider/$encId/playlist.m3u8'
        : '/range/$encProvider/$encId/track.${_extensionForMime(handle.mimeType)}';
    final host =
        '${InternetAddress.loopbackIPv4.address}:${_server?.port ?? request.uri.port}';
    final targetUri = Uri.http(host, targetPath);
    request.response.statusCode = HttpStatus.found;
    request.response.headers.set(
      HttpHeaders.locationHeader,
      targetUri.toString(),
    );
    await request.response.close();
  }

  Future<void> _handleHls(
    HttpRequest request,
    bool isHead,
    String trackId,
    ProviderStreamResolver resolver,
  ) async {
    var handle = await _cache.acquire(resolver, trackId);
    if (handle == null || !handle.isHls || handle.hlsPlaylistBody == null) {
      handle = await _cache.acquire(resolver, trackId, forceRefresh: true);
    }
    if (handle == null || !handle.isHls || handle.hlsPlaylistBody == null) {
      request.response.statusCode = HttpStatus.badGateway;
      await request.response.close();
      return;
    }

    final bodyBytes = utf8.encode(handle.hlsPlaylistBody!);
    request.response.statusCode = HttpStatus.ok;
    request.response.headers.set(
      HttpHeaders.contentTypeHeader,
      'application/vnd.apple.mpegurl; charset=utf-8',
    );
    request.response.headers.set(
      HttpHeaders.cacheControlHeader,
      'no-cache, no-store',
    );
    request.response.contentLength = bodyBytes.length;
    if (!isHead) {
      request.response.add(bodyBytes);
    }
    await request.response.close();
  }

  Future<void> _handleRange(
    HttpRequest request,
    bool isHead,
    String provider,
    String trackId,
    ProviderStreamResolver resolver,
  ) async {
    final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
    final parsedRange = _ByteRange.parse(rangeHeader);

    if (isHead) {
      final handle = await _cache.acquire(resolver, trackId);
      if (handle == null || handle.totalBytes <= 0) {
        request.response.statusCode = HttpStatus.badGateway;
        await request.response.close();
        return;
      }
      final total = handle.totalBytes;
      final start = parsedRange?.start ?? 0;
      final endEx = parsedRange?.endEx != null && parsedRange!.endEx! < total
          ? parsedRange.endEx!
          : total;
      if (start < 0 || start >= total || endEx <= start) {
        request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        request.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes */$total',
        );
        await request.response.close();
        return;
      }
      request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      request.response.headers.set(
        HttpHeaders.contentTypeHeader,
        handle.mimeType,
      );
      request.response.contentLength = endEx - start;
      if (parsedRange != null) {
        request.response.statusCode = HttpStatus.partialContent;
        request.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-${endEx - 1}/$total',
        );
      } else {
        request.response.statusCode = HttpStatus.ok;
      }
      await request.response.close();
      return;
    }

    final key = '$provider:$trackId';
    final source = _rangeSources.putIfAbsent(
      key,
      () => RangedProviderAudioSource(
        providerTrackId: trackId,
        resolver: resolver,
        httpClient: _httpClient,
        streamCache: _cache,
      ),
    );
    if (_rangeSources.length > 48) {
      _rangeSources.remove(_rangeSources.keys.first);
    }

    final sourceResp = await source.request(
      parsedRange?.start,
      parsedRange?.endEx,
    );
    final offset = sourceResp.offset ?? (parsedRange?.start ?? 0);
    final contentLen = sourceResp.contentLength;
    final totalLen = sourceResp.sourceLength;

    request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    request.response.headers.set(
      HttpHeaders.contentTypeHeader,
      sourceResp.contentType,
    );
    if (parsedRange != null && contentLen != null && totalLen != null) {
      request.response.statusCode = HttpStatus.partialContent;
      request.response.contentLength = contentLen;
      request.response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $offset-${offset + contentLen - 1}/$totalLen',
      );
    } else {
      request.response.statusCode = HttpStatus.ok;
      if (contentLen != null) {
        request.response.contentLength = contentLen;
      }
    }

    final done = Completer<void>();
    late final StreamSubscription<List<int>> sub;
    sub = sourceResp.stream.listen(
      (chunk) {
        try {
          request.response.add(chunk);
        } on Object {
          if (!done.isCompleted) done.complete();
        }
      },
      onError: (Object _) {
        if (!done.isCompleted) done.complete();
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
      cancelOnError: true,
    );

    unawaited(
      request.response.done
          .then((_) {
            sub.cancel();
            if (!done.isCompleted) done.complete();
          })
          .catchError((Object _) {
            sub.cancel();
            if (!done.isCompleted) done.complete();
          }),
    );

    await done.future;
    await sub.cancel().catchError((Object _) {});
    try {
      await request.response.close();
    } on Object {
      // Socket already closed by AVPlayer after reading requested byte range.
    }
  }

  Future<void> close() async {
    _closed = true;
    final server = _server;
    _server = null;
    _rangeSources.clear();
    if (server != null) {
      await server.close(force: true);
    }
  }
}

class _ByteRange {
  const _ByteRange(this.start, this.endEx);
  final int start;
  final int? endEx;

  static _ByteRange? parse(String? header) {
    if (header == null) return null;
    final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(header.trim());
    if (m == null) return null;
    final start = int.tryParse(m.group(1)!);
    if (start == null || start < 0) return null;
    final endStr = m.group(2)!;
    if (endStr.isEmpty) return _ByteRange(start, null);
    final endInclusive = int.tryParse(endStr);
    if (endInclusive == null || endInclusive < start) return null;
    return _ByteRange(start, endInclusive + 1);
  }
}
