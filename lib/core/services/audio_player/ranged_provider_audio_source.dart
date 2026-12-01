// StreamAudioSource is experimental in just_audio 0.10, like the others here.
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:just_audio/just_audio.dart';
import 'package:owlsonic/core/services/cloud/cloud_playback_source.dart';

/// How a provider URL takes a byte range.
enum ProviderRangeStyle {
  /// A standard `Range: bytes=a-b` header.
  header,

  /// A `range=a-b` query parameter (some YouTube player clients).
  queryParameter,
}

/// A playable direct stream of a provider song: a URL the player can read in
/// pieces. It is a bearer URL - held in memory, never logged or stored.
class ProviderStreamHandle {
  const ProviderStreamHandle({
    required this.url,
    required this.totalBytes,
    required this.mimeType,
    this.rangeStyle = ProviderRangeStyle.header,
    this.isHls = false,
    this.hlsPlaylistBody,
  });

  const ProviderStreamHandle.hls({
    required this.url,
    required String this.hlsPlaylistBody,
    this.mimeType = 'application/vnd.apple.mpegurl',
  }) : totalBytes = 0,
       rangeStyle = ProviderRangeStyle.header,
       isHls = true;

  final Uri url;
  final int totalBytes;
  final String mimeType;
  final ProviderRangeStyle rangeStyle;
  final bool isHls;
  final String? hlsPlaylistBody;

  @override
  String toString() => isHls
      ? 'ProviderStreamHandle.hls(<url>)'
      : 'ProviderStreamHandle(<url>, $totalBytes bytes)';
}

/// What the provider integration must offer to stream before a download
/// finishes. `null` means no usable stream (unsupported container, bot check,
/// DRM): the caller keeps the download-first path.
abstract interface class ProviderStreamResolver {
  Future<ProviderStreamHandle?> acquire(String providerTrackId);
}

/// Short-TTL in-memory cache + in-flight deduplicator for
/// [ProviderStreamResolver] handles so a preview probe in
/// `SearchPreviewLauncher` and subsequent probes in [RangedProviderAudioSource]
/// reuse a freshly acquired handle instead of hitting the provider repeatedly.
class ProviderStreamCache {
  ProviderStreamCache({
    DateTime Function()? now,
    this.ttl = const Duration(seconds: 45),
    this.maxEntries = 64,
  }) : _now = now ?? DateTime.now;

  /// Default process-wide cache keyed per [ProviderStreamResolver] identity.
  static final ProviderStreamCache shared = ProviderStreamCache(
    ttl: const Duration(minutes: 4),
    maxEntries: 128,
  );

  final DateTime Function() _now;
  final Duration ttl;
  final int maxEntries;
  final Expando<_ResolverBucket> _buckets = Expando<_ResolverBucket>(
    'ProviderStreamCache',
  );

  ProviderStreamResolver _unwrap(ProviderStreamResolver resolver) =>
      resolver is CachingProviderStreamResolver ? resolver._inner : resolver;

  _ResolverBucket _bucketFor(ProviderStreamResolver resolver) {
    final target = _unwrap(resolver);
    return _buckets[target] ??= _ResolverBucket();
  }

  /// Synchronous non-blocking check for a still-fresh cached handle.
  ProviderStreamHandle? peek(
    ProviderStreamResolver resolver,
    String providerTrackId,
  ) {
    final bucket = _buckets[_unwrap(resolver)];
    if (bucket == null) return null;
    final cached = bucket.entries[providerTrackId];
    if (cached == null) return null;
    if (cached.expiresAt.isAfter(_now())) return cached.handle;
    bucket.entries.remove(providerTrackId);
    return null;
  }

  Future<ProviderStreamHandle?> acquire(
    ProviderStreamResolver resolver,
    String providerTrackId, {
    bool forceRefresh = false,
  }) {
    final target = _unwrap(resolver);
    final bucket = _bucketFor(target);
    if (!forceRefresh) {
      final cached = bucket.entries[providerTrackId];
      if (cached != null) {
        if (cached.expiresAt.isAfter(_now())) {
          return Future.value(cached.handle);
        }
        bucket.entries.remove(providerTrackId);
      }
      final existing = bucket.inFlight[providerTrackId];
      if (existing != null) return existing;
    } else {
      bucket.entries.remove(providerTrackId);
      final refreshing = bucket.refreshInFlight[providerTrackId];
      if (refreshing != null) return refreshing;
    }

    final map = forceRefresh ? bucket.refreshInFlight : bucket.inFlight;
    late final Future<ProviderStreamHandle?> future;
    future = target
        .acquire(providerTrackId)
        .then((handle) {
          if (handle != null) {
            _store(bucket, providerTrackId, handle);
          }
          return handle;
        })
        .whenComplete(() {
          if (identical(map[providerTrackId], future)) {
            map.remove(providerTrackId);
          }
        });
    map[providerTrackId] = future;
    return future;
  }

  void put(
    ProviderStreamResolver resolver,
    String providerTrackId,
    ProviderStreamHandle handle,
  ) {
    _store(_bucketFor(resolver), providerTrackId, handle);
  }

  /// Evicts a cached handle after a 401/403/404 rejection unless another
  /// concurrent renewal already replaced it with a different URL.
  void invalidate(
    ProviderStreamResolver resolver,
    String providerTrackId, {
    Uri? rejectedUrl,
  }) {
    final bucket = _buckets[_unwrap(resolver)];
    if (bucket == null) return;
    if (rejectedUrl != null) {
      final cached = bucket.entries[providerTrackId];
      if (cached != null && cached.handle.url != rejectedUrl) {
        return;
      }
    }
    bucket.entries.remove(providerTrackId);
  }

  void _store(
    _ResolverBucket bucket,
    String providerTrackId,
    ProviderStreamHandle handle,
  ) {
    if (!bucket.entries.containsKey(providerTrackId) &&
        bucket.entries.length >= maxEntries) {
      bucket.entries.remove(bucket.entries.keys.first);
    }
    bucket.entries[providerTrackId] = _CachedHandle(handle, _now().add(ttl));
  }
}

class _CachedHandle {
  const _CachedHandle(this.handle, this.expiresAt);
  final ProviderStreamHandle handle;
  final DateTime expiresAt;
}

class _ResolverBucket {
  final entries = <String, _CachedHandle>{};
  final inFlight = <String, Future<ProviderStreamHandle?>>{};
  final refreshInFlight = <String, Future<ProviderStreamHandle?>>{};
}

/// Decorator applying [ProviderStreamCache] to a [ProviderStreamResolver].
class CachingProviderStreamResolver implements ProviderStreamResolver {
  CachingProviderStreamResolver(this._inner, {ProviderStreamCache? cache})
    : _cache = cache ?? ProviderStreamCache.shared;

  final ProviderStreamResolver _inner;
  final ProviderStreamCache _cache;

  @override
  Future<ProviderStreamHandle?> acquire(String providerTrackId) =>
      _cache.acquire(_inner, providerTrackId);

  void invalidate(String providerTrackId, {Uri? rejectedUrl}) =>
      _cache.invalidate(_inner, providerTrackId, rejectedUrl: rejectedUrl);
}

/// Reads a provider stream for the engine in bounded pieces (providers
/// throttle one long request), supports seeking, and re-acquires the URL once
/// if the provider rejects it.
class RangedProviderAudioSource extends StreamAudioSource {
  RangedProviderAudioSource({
    required this.providerTrackId,
    required ProviderStreamResolver resolver,
    HttpClient? httpClient,
    ProviderStreamCache? streamCache,
    this.chunkBytes = 512 * 1024,
    this.responseTimeout = const Duration(seconds: 20),
    super.tag,
  }) : _resolver = resolver,
       _http = httpClient ?? _sharedHttp,
       _cache = streamCache ?? ProviderStreamCache.shared;

  static final HttpClient _sharedHttp = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..idleTimeout = const Duration(seconds: 15);

  final String providerTrackId;
  final ProviderStreamResolver _resolver;
  final HttpClient _http;
  final ProviderStreamCache _cache;
  final int chunkBytes;
  final Duration responseTimeout;
  ProviderStreamHandle? _handle;
  Future<ProviderStreamHandle?>? _acquiring;

  Future<ProviderStreamHandle?> _acquireHandle({bool forceRefresh = false}) {
    if (!forceRefresh && _handle != null) return Future.value(_handle);
    if (!forceRefresh && _acquiring != null) return _acquiring!;
    late final Future<ProviderStreamHandle?> future;
    future = _cache
        .acquire(_resolver, providerTrackId, forceRefresh: forceRefresh)
        .then((handle) {
          _handle = handle;
          return handle;
        })
        .whenComplete(() {
          if (identical(_acquiring, future)) {
            _acquiring = null;
          }
        });
    _acquiring = future;
    return future;
  }

  void _invalidateHandle(ProviderStreamHandle rejected) {
    if (identical(_handle, rejected) || _handle?.url == rejected.url) {
      _handle = null;
    }
    _cache.invalidate(_resolver, providerTrackId, rejectedUrl: rejected.url);
  }

  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    var handle = await _acquireHandle();
    if (handle == null) throw const PlaybackUnavailable('provider_stream');
    final from = start ?? 0;
    var to = math.min(end ?? handle.totalBytes, handle.totalBytes);
    if (from < 0 || from >= handle.totalBytes || to <= from) {
      throw const PlaybackUnavailable('bad_range');
    }
    // Open the first chunk and verify headers now so a rejected URL is renewed
    // before the engine gets a StreamAudioResponse; body bytes stream lazily
    // without buffering 4 MB in RAM first.
    var first = await _openChunk(handle, from, math.min(from + chunkBytes, to));
    if (first == null) {
      _invalidateHandle(handle);
      handle = await _acquireHandle(forceRefresh: true);
      if (handle == null) throw const PlaybackUnavailable('provider_stream');
      to = math.min(end ?? handle.totalBytes, handle.totalBytes);
      if (from < 0 || from >= handle.totalBytes || to <= from) {
        throw const PlaybackUnavailable('bad_range');
      }
      first = await _openChunk(handle, from, math.min(from + chunkBytes, to));
      if (first == null) throw const PlaybackUnavailable('provider_rejected');
    }
    final live = handle;
    return StreamAudioResponse(
      rangeRequestsSupported: true,
      sourceLength: live.totalBytes,
      contentLength: to - from,
      offset: from,
      contentType: live.mimeType,
      stream: _pieces(live, from, to, first),
    );
  }

  Stream<List<int>> _pieces(
    ProviderStreamHandle initialHandle,
    int from,
    int to,
    _OpenedChunk first,
  ) async* {
    var activeHandle = initialHandle;
    var position = from;
    await for (final part in _streamChunk(first)) {
      position += part.length;
      yield part;
    }
    var renewedMidStream = false;
    while (position < to) {
      final next = math.min(position + chunkBytes, to);
      var opened = await _openChunk(activeHandle, position, next);
      if (opened == null) {
        if (renewedMidStream) {
          throw const PlaybackUnavailable('provider_chunk');
        }
        renewedMidStream = true;
        _invalidateHandle(activeHandle);
        final refreshed = await _acquireHandle(forceRefresh: true);
        if (refreshed == null) {
          throw const PlaybackUnavailable('provider_stream');
        }
        if (to > refreshed.totalBytes) {
          throw const PlaybackUnavailable('short_range');
        }
        activeHandle = refreshed;
        opened = await _openChunk(activeHandle, position, next);
        if (opened == null) {
          throw const PlaybackUnavailable('provider_rejected');
        }
      }
      await for (final part in _streamChunk(opened)) {
        position += part.length;
        yield part;
      }
    }
  }

  /// Opens a ranged request for `[from, to)`, returning `null` if the provider
  /// rejected the URL (401/403/404).
  Future<_OpenedChunk?> _openChunk(
    ProviderStreamHandle handle,
    int from,
    int to,
  ) async {
    final expectedLength = to - from;
    final last = to - 1;
    final uri = handle.rangeStyle == ProviderRangeStyle.queryParameter
        ? handle.url.replace(
            queryParameters: {
              ...handle.url.queryParameters,
              'range': '$from-$last',
            },
          )
        : handle.url;
    final request = await _http
        .getUrl(uri)
        .timeout(
          responseTimeout,
          onTimeout: () => throw const PlaybackUnavailable('timeout'),
        );
    if (handle.rangeStyle == ProviderRangeStyle.header) {
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=$from-$last');
    }
    final response = await request.close().timeout(
      responseTimeout,
      onTimeout: () {
        _abort(request);
        throw const PlaybackUnavailable('timeout');
      },
    );
    final status = response.statusCode;
    if (status == 401 || status == 403 || status == 404) {
      await _drainOrAbort(request, response);
      return null;
    }
    if (status != HttpStatus.ok && status != HttpStatus.partialContent) {
      await _drainOrAbort(request, response);
      throw PlaybackUnavailable('http_$status');
    }
    if (handle.rangeStyle == ProviderRangeStyle.header &&
        status == HttpStatus.ok &&
        !(from == 0 && to == handle.totalBytes)) {
      _abort(request, response);
      throw const PlaybackUnavailable('range_not_supported');
    }
    if (response.contentLength > expectedLength) {
      _abort(request, response);
      throw const PlaybackUnavailable('range_not_supported');
    }
    if (response.contentLength >= 0 &&
        response.contentLength < expectedLength) {
      _abort(request, response);
      throw const PlaybackUnavailable('short_range');
    }
    return _OpenedChunk(
      request: request,
      response: response,
      expectedLength: expectedLength,
    );
  }

  Stream<Uint8List> _streamChunk(_OpenedChunk chunk) async* {
    var received = 0;
    var completedCleanly = false;
    final timed = chunk.response.timeout(
      responseTimeout,
      onTimeout: (sink) {
        _abort(chunk.request, chunk.response);
        sink.addError(const PlaybackUnavailable('timeout'));
        sink.close();
      },
    );
    try {
      await for (final part in timed) {
        if (part.isEmpty) continue;
        received += part.length;
        if (received > chunk.expectedLength) {
          _abort(chunk.request, chunk.response);
          throw const PlaybackUnavailable('range_not_supported');
        }
        yield part is Uint8List ? part : Uint8List.fromList(part);
      }
      if (received != chunk.expectedLength) {
        _abort(chunk.request, chunk.response);
        throw const PlaybackUnavailable('short_range');
      }
      completedCleanly = true;
    } finally {
      if (!completedCleanly) {
        _abort(chunk.request, chunk.response);
      }
    }
  }

  static Future<void> _drainOrAbort(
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
}

class _OpenedChunk {
  const _OpenedChunk({
    required this.request,
    required this.response,
    required this.expectedLength,
  });

  final HttpClientRequest request;
  final HttpClientResponse response;
  final int expectedLength;
}

/// One audio-only stream a provider offered.
class OfferedAudioStream {
  const OfferedAudioStream({
    required this.url,
    required this.totalBytes,
    required this.isMp4Audio,
    required this.bitrate,
    required this.usesRangeHeader,
    this.isThrottled = false,
  });

  final Uri url;
  final int totalBytes;

  /// MP4/AAC audio: the only container every target platform decodes
  /// natively and that can be read while it downloads. WebM/Opus is not
  /// (iOS cannot decode it, and the download path converts it with FFmpeg).
  final bool isMp4Audio;
  final int bitrate;
  final bool usesRangeHeader;
  final bool isThrottled;
}

/// The stream to play directly, or null to keep the download-first path.
ProviderStreamHandle? chooseDirectStream(
  List<OfferedAudioStream> offered, {
  String mimeType = 'audio/mp4',
}) {
  final mp4 = offered.where((s) => s.isMp4Audio && s.totalBytes > 0).toList();
  if (mp4.isEmpty) return null;
  mp4.sort((a, b) {
    if (a.isThrottled != b.isThrottled) {
      return a.isThrottled ? 1 : -1;
    }
    return b.bitrate.compareTo(a.bitrate);
  });
  final best = mp4.first;
  return ProviderStreamHandle(
    url: best.url,
    totalBytes: best.totalBytes,
    mimeType: mimeType,
    rangeStyle: best.usesRangeHeader
        ? ProviderRangeStyle.header
        : ProviderRangeStyle.queryParameter,
  );
}
