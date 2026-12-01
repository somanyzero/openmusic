import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show MissingPluginException;

import 'package:ffmpeg_kit_flutter_new_audio/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_audio/return_code.dart';
import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/core/native/owlsonic_native_bridge.dart';
import 'package:owlsonic/core/services/audio_player/ranged_provider_audio_source.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/core/utils/audio_file_name.dart';
import 'package:owlsonic/layers/domain/entities/operation_cancellation.dart';
import 'package:owlsonic/layers/domain/entities/resolved_track_input.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/repositories/track_source.dart';
import 'package:owlsonic/layers/data/datasources/remote/youtube_worker_isolate.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

/// Asks YouTube whether [videoId] is behind the "confirm you're not a bot"
/// wall for this network.
typedef YouTubeBotCheckProbe = Future<bool> Function(String videoId);

/// Executes FFmpeg arguments; injectable so unit tests can verify muxed/WebM
/// extraction without native platform channels.
typedef YouTubeFfmpegRunner =
    Future<bool> Function(
      List<String> arguments,
      OperationCancellation? cancellation,
    );

typedef _NamedClient = ({String name, YoutubeApiClient client});

class YoutubeTrackSource
    implements TrackSource, DirectDownloadSource, ProviderStreamResolver {
  YoutubeTrackSource({
    YoutubeExplode? youtube,
    YouTubeBotCheckProbe? botCheck,
    YouTubeFfmpegRunner? ffmpegRunner,
    Dio? streamDio,
    Duration metadataTimeout = _defaultMetadataTimeout,
  }) : _injectedYoutube = youtube,
       _botCheck = botCheck ?? _probeBotCheck,
       _ffmpegRunner = ffmpegRunner,
       _metadataTimeout = metadataTimeout,
       _streamDio =
           streamDio ??
           Dio(
             BaseOptions(
               connectTimeout: const Duration(seconds: 15),
               responseType: ResponseType.stream,
             ),
           );

  final YoutubeExplode? _injectedYoutube;
  final YouTubeBotCheckProbe _botCheck;
  final YouTubeFfmpegRunner? _ffmpegRunner;
  final Duration _metadataTimeout;

  static const _defaultMetadataTimeout = Duration(seconds: 30);

  /// Audio is fetched here, not with youtube_explode's stream client: on a
  /// 403 that one re-requests the manifest and tries again with no limit,
  /// which hung downloads for minutes and kept hammering YouTube.
  final Dio _streamDio;
  YoutubeWorkerIsolate? _worker;

  YoutubeWorkerIsolate get _backgroundWorker =>
      _worker ??= YoutubeWorkerIsolate();

  void close() {
    _streamDio.close(force: true);
    final worker = _worker;
    _worker = null;
    worker?.close();
    final injected = _injectedYoutube;
    if (injected != null) {
      try {
        injected.close();
      } catch (_) {}
    }
  }

  static void _log(String message) =>
      AppLogger.info('[YouTube] $message', operation: 'youtube.download');

  @override
  SourceType get sourceType => SourceType.youtube;

  @override
  bool canHandle(String input) {
    final uri = Uri.tryParse(input.trim());
    if (uri == null) return false;
    final host = uri.host.toLowerCase().replaceFirst('www.', '');
    return host == 'youtu.be' ||
        host == 'youtube.com' ||
        host == 'm.youtube.com' ||
        host == 'music.youtube.com';
  }

  bool _isPlaylist(String input) {
    final uri = Uri.tryParse(input);
    return uri?.queryParameters['list']?.isNotEmpty == true &&
        uri?.queryParameters['v'] == null;
  }

  @override
  Future<ResolvedTrackInput> resolve(String input) async {
    if (!canHandle(input)) throw UnsupportedSourceFailure(input);
    try {
      if (_isPlaylist(input)) {
        final listId = PlaylistId.parsePlaylistId(input);
        if (listId == null) throw UnsupportedSourceFailure(input);
        // Mixes (RD…) are generated and endless; LL/WL are private to the user.
        if (listId.startsWith('RD') || listId == 'LL' || listId == 'WL') {
          throw const UnsupportedMediaFailure('YouTube mix or private list');
        }
        return await _resolvePlaylist(input);
      }
      // Channels, @handles and YouTube Music album pages are not videos; reject
      // them here with a clear failure instead of an ArgumentError.
      final videoId = VideoId.parseVideoId(_withoutShortsQuery(input));
      if (videoId == null) {
        throw UnsupportedSourceFailure(input);
      }
      return ResolvedTrackInput.single(
        await _explainBotCheck(videoId, () => _resolveVideo(videoId)),
      );
    } on TimeoutException {
      throw const NetworkFailure();
    }
  }

  /// youtube_explode reports YouTube's bot check as "video unavailable" (the
  /// watch page lacks the video) or "unplayable", which reads like a dead
  /// link. Ask YouTube once what really happened.
  Future<T> _explainBotCheck<T>(
    String videoId,
    Future<T> Function() operation,
  ) async {
    try {
      return await operation();
    } on YoutubeExplodeException catch (error) {
      if (await _isBotCheck(videoId, error)) {
        throw const YouTubeFailure(botCheck: true);
      }
      rethrow;
    }
  }

  Future<bool> _isBotCheck(String videoId, Object error) async {
    if (error is YouTubeFailure) return error.botCheck;
    if (isYouTubeBotCheckMessage('$error')) return true;
    if (error is! VideoUnavailableException &&
        error is! VideoUnplayableException) {
      return false;
    }
    return _botCheck(videoId).catchError((Object _) => false);
  }

  static Future<bool> _probeBotCheck(String videoId) async {
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 10),
        receiveTimeout: const Duration(seconds: 10),
      ),
    );
    try {
      final response = await dio
          .post<Map<String, dynamic>>(
            'https://www.youtube.com/youtubei/v1/player?prettyPrint=false',
            data: {
              'videoId': videoId,
              'context': {
                'client': {
                  'clientName': 'ANDROID',
                  'clientVersion': '20.10.38',
                  'androidSdkVersion': 34,
                  'hl': 'en',
                },
              },
            },
          )
          .timeout(const Duration(seconds: 15));
      final status = response.data?['playabilityStatus'];
      return status is Map &&
          status['status'] == 'LOGIN_REQUIRED' &&
          isYouTubeBotCheckMessage('${status['reason']}');
    } finally {
      dio.close(force: true);
    }
  }

  /// youtube_explode only matches `/shorts/<id>` at the very end of the URL,
  /// but shared Shorts links carry `?si=…` / `?feature=share`.
  static String _withoutShortsQuery(String input) {
    final uri = Uri.tryParse(input.trim());
    if (uri == null || !uri.path.startsWith('/shorts/')) return input;
    return Uri(scheme: uri.scheme, host: uri.host, path: uri.path).toString();
  }

  Future<TrackPreview> _resolveVideo(String input) async {
    final injected = _injectedYoutube;
    final video = injected != null
        ? await injected.videos.get(input).timeout(_metadataTimeout)
        : await _backgroundWorker.getVideo(input, _metadataTimeout);
    if (video.isLive) {
      throw const UnsupportedMediaFailure('YouTube live stream');
    }
    return previewFromVideo(video);
  }

  Future<ResolvedTrackInput> _resolvePlaylist(String input) async {
    final injected = _injectedYoutube;
    if (injected == null) {
      final result = await _backgroundWorker.resolvePlaylist(
        input,
        _metadataTimeout,
      );
      if (result.tracks.isEmpty) {
        throw const EmptyResultFailure('resolve YouTube playlist');
      }
      return result;
    }
    final playlist = await injected.playlists
        .get(input)
        .timeout(_metadataTimeout);
    final previews = <TrackPreview>[];
    final issues = <TrackResolutionIssue>[];
    await for (final video
        in injected.playlists.getVideos(playlist.id).timeout(_metadataTimeout)) {
      if (video.isLive) {
        issues.add(
          TrackResolutionIssue(
            label: video.title,
            reason: TrackResolutionIssueReason.unsupported,
          ),
        );
        continue;
      }
      previews.add(previewFromVideo(video));
    }
    if (previews.isEmpty) {
      throw const EmptyResultFailure('resolve YouTube playlist');
    }
    return ResolvedTrackInput(
      input: input,
      sourceType: SourceType.youtube,
      tracks: previews,
      issues: issues,
      collection: ResolvedTrackCollection(
        id: 'youtube:playlist:${playlist.id.value}',
        name: playlist.title,
        description: playlist.description,
        imageUrl: playlist.thumbnails.highResUrl,
      ),
    );
  }

  @override
  TrackPreview? previewForDownload(
    String originalUrl, {
    String? title,
    String? artist,
  }) {
    final videoId = VideoId.parseVideoId(_withoutShortsQuery(originalUrl));
    if (videoId == null) return null;
    return TrackPreview(
      id: videoId,
      title: title ?? videoId,
      artist: artist ?? 'Unknown Artist',
      source: SourceType.youtube,
      originalUrl: originalUrl,
      urlFile: '',
    );
  }

  TrackPreview previewFromVideo(Video video) => TrackPreview(
    id: video.id.value,
    title: video.title,
    artist: video.author,
    artistId: video.channelId.value.isEmpty
        ? null
        : 'youtube:artist:${video.channelId.value}',
    artworkUrl: video.thumbnails.highResUrl,
    duration: video.duration,
    source: SourceType.youtube,
    originalUrl: video.url,
    year: video.publishDate?.year ?? video.uploadDate?.year,
    urlFile: '',
  );

  Future<List<Video>> search(String query, {int limit = 10}) async {
    try {
      final injected = _injectedYoutube;
      if (injected == null) {
        return await _backgroundWorker.search(query, limit, _metadataTimeout);
      }
      final results = await injected.search
          .search(query)
          .timeout(_metadataTimeout);
      return results.where((video) => !video.isLive).take(limit).toList();
    } on TimeoutException {
      throw const NetworkFailure();
    }
  }

  @override
  Future<String> download(
    TrackPreview track, {
    OperationCancellation? cancellation,
  }) async {
    cancellation?.throwIfCancelled();
    final directory = await getApplicationDocumentsDirectory();
    final outputName =
        '${audioFileBase(artist: track.artist, title: track.title, source: 'youtube', id: track.id)}.m4a';
    final output = File(p.join(directory.path, outputName));
    if (await output.exists()) {
      _log('${track.id}: already downloaded');
      return outputName;
    }

    final watch = Stopwatch()..start();
    _log('${track.id}: download started');
    try {
      final name = await _explainBotCheck(
        track.id,
        () => _downloadWithFallbacks(
          track,
          output,
          outputName,
          cancellation,
        ),
      );
      _log('${track.id}: done in ${watch.elapsedMilliseconds}ms');
      return name;
    } on TimeoutException {
      _log('${track.id}: timed out after ${watch.elapsedMilliseconds}ms');
      throw const NetworkFailure();
    } on YouTubeFailure catch (error) {
      _log(
        '${track.id}: YouTube failure after ${watch.elapsedMilliseconds}ms: '
        '${_describe(error)}',
      );
      rethrow;
    } catch (error) {
      _log(
        '${track.id}: failed after ${watch.elapsedMilliseconds}ms: '
        '${_describe(error)}',
      );
      rethrow;
    }
  }

  static String _describe(Object error) =>
      '${error.runtimeType}: ${'$error'.split('\n').first}';

  Future<String> _downloadWithFallbacks(
    TrackPreview track,
    File output,
    String outputName,
    OperationCancellation? cancellation,
  ) async {
    var botCheckSeen = false;
    for (var attempt = 0; ; attempt++) {
      final client = _manifestClients[attempt];
      final watch = Stopwatch()..start();
      try {
        return await _downloadWith(
          track,
          output,
          outputName,
          client,
          cancellation,
        );
      } on OperationCancelledException {
        _log('${track.id}: cancelled');
        rethrow;
      } catch (error) {
        _log(
          '${track.id}: client ${client.name} failed after '
          '${watch.elapsedMilliseconds}ms: ${_describe(error)}',
        );
        // Keep the bot-check probe result until all bounded client fallbacks
        // have failed, because another client can still serve playable streams.
        final botCheck = botCheckSeen || await _isBotCheck(track.id, error);
        botCheckSeen |= botCheck;
        _log(
          '${track.id}: bot-check probe says ${botCheck ? 'blocked' : 'not blocked'}',
        );
        // YouTube regularly rejects one player client (403, empty manifest,
        // throttled stream); another client usually still works.
        if (attempt + 1 >= _manifestClients.length) {
          if (botCheckSeen) throw const YouTubeFailure(botCheck: true);
          rethrow;
        }
        cancellation?.throwIfCancelled();
      }
    }
  }

  /// A direct stream of [videoId] the player can read while it is fetched, or
  /// null (keep the download-first path). Progressive MP4 (`manifest.muxed`,
  /// `itag=18`) is preferred over adaptive `audioOnly` because YouTube enforces
  /// a 1 MB PO-token (`403`) cutoff on `adaptiveFormats` without browser WebView
  /// attestation, whereas `muxed` MP4 serves full ranged HTTP `206` responses.
  @override
  Future<ProviderStreamHandle?> acquire(String providerTrackId) =>
      directStream(providerTrackId);

  Future<YoutubeManifestSnapshot> _fetchManifestSnapshot(
    String videoId,
    _NamedClient client,
  ) async {
    final injected = _injectedYoutube;
    if (injected == null) {
      return _backgroundWorker.getManifest(
        videoId,
        client.name,
        _manifestTimeout,
      );
    }
    final manifest = await injected.videos.streams
        .getManifest(
          videoId,
          ytClients: [client.client],
          requireWatchPage: false,
        )
        .timeout(_manifestTimeout);
    OfferedAudioStream toOffered(StreamInfo stream) => OfferedAudioStream(
      url: stream.url,
      totalBytes: stream.size.totalBytes,
      isMp4Audio: stream.container == StreamContainer.mp4,
      bitrate: stream.bitrate.bitsPerSecond,
      usesRangeHeader:
          stream.url.queryParameters['c']?.startsWith('ANDROID') == true,
      isThrottled: stream.isThrottled,
    );
    return YoutubeManifestSnapshot(
      muxedCount: manifest.muxed.length,
      audioOnlyCount: manifest.audioOnly.length,
      muxedOffered: [for (final s in manifest.muxed) toOffered(s)],
      audioOnlyOffered: [for (final s in manifest.audioOnly) toOffered(s)],
      downloadCandidates: _selectCandidateStreams(manifest)
          .map(
            (s) => YoutubeDownloadCandidate(
              tag: s.tag,
              isMuxed: s is MuxedStreamInfo,
              containerName: s.container.name,
              isMp4Container: s.container == StreamContainer.mp4,
              kiloBitsPerSecond: s.bitrate.kiloBitsPerSecond.round(),
              totalBytes: s.size.totalBytes,
              isThrottled: s.isThrottled,
              url: s.url,
            ),
          )
          .toList(growable: false),
    );
  }

  Future<ProviderStreamHandle?> directStream(String videoId) async {
    Future<ProviderStreamHandle?> probeClient(_NamedClient client) async {
      try {
        final snapshot = await _fetchManifestSnapshot(videoId, client);
        return chooseDirectStream(
              snapshot.muxedOffered,
              mimeType: 'video/mp4',
            ) ??
            chooseDirectStream(
              snapshot.audioOnlyOffered,
              mimeType: 'audio/mp4',
            );
      } on Object catch (error) {
        _log(
          '$videoId: no direct stream with ${client.name}: ${_describe(error)}',
        );
        return null;
      }
    }

    // Hedged request: start client #0 immediately; if it hasn't completed after
    // 220ms, race client #1 concurrently so tail latency is cut in half while
    // fast/cached responses still issue only 1 request.
    final done = Completer<ProviderStreamHandle?>();
    var pending = 1;
    Timer? hedgeTimer;

    void finishOne(ProviderStreamHandle? result) {
      pending--;
      if (done.isCompleted) return;
      if (result != null) {
        hedgeTimer?.cancel();
        done.complete(result);
      } else if (pending == 0 && !(hedgeTimer?.isActive ?? false)) {
        done.complete(null);
      }
    }

    unawaited(probeClient(_manifestClients[0]).then(finishOne));
    if (_manifestClients.length > 1) {
      hedgeTimer = Timer(const Duration(milliseconds: 220), () {
        if (done.isCompleted) return;
        pending++;
        unawaited(probeClient(_manifestClients[1]).then(finishOne));
      });
    }

    final raced = await done.future;
    hedgeTimer?.cancel();
    if (raced != null) return raced;

    for (var i = 2; i < _manifestClients.length; i++) {
      final fallback = await probeClient(_manifestClients[i]);
      if (fallback != null) return fallback;
    }
    return null;
  }

  static const _stallTimeout = Duration(seconds: 30);

  /// A throttled stream can stall for minutes while youtube_explode retries
  /// internally. `await for` + `Stream.timeout` does not help: leaving the
  /// loop awaits the subscription's cancel, which waits for those retries.
  /// Here a stall fails the download at once and the cancel runs detached.
  @visibleForTesting
  static Future<void> pipeWithStallTimeout(
    Stream<List<int>> stream,
    IOSink sink,
    OperationCancellation? cancellation, {
    Duration stallTimeout = _stallTimeout,
  }) {
    final done = Completer<void>();
    late final StreamSubscription<List<int>> subscription;
    Timer? stall;
    void fail(Object error, [StackTrace? stackTrace]) {
      if (done.isCompleted) return;
      stall?.cancel();
      unawaited(subscription.cancel().catchError((Object _) {}));
      done.completeError(error, stackTrace);
    }

    void arm() {
      stall?.cancel();
      stall = Timer(
        stallTimeout,
        () => fail(TimeoutException('YouTube stream stalled', stallTimeout)),
      );
    }

    subscription = stream.listen(
      (bytes) {
        if (cancellation?.isCancelled == true) {
          fail(const OperationCancelledException());
          return;
        }
        sink.add(bytes);
        arm();
      },
      onError: fail,
      onDone: () {
        stall?.cancel();
        if (!done.isCompleted) done.complete();
      },
      cancelOnError: true,
    );
    cancellation?.whenCancelled.then(
      (_) => fail(const OperationCancelledException()),
    );
    arm();
    return done.future;
  }

  static const _manifestTimeout = Duration(seconds: 45);

  /// Ordered player clients. `androidSdkless` and `android` (without watch-page
  /// HTML scraping) serve progressive `itag=18` MP4 streams without PO tokens;
  /// `androidVr` is avoided because YouTube gates it behind `LOGIN_REQUIRED`
  /// bot checks on consumer and VPN networks.
  static final _manifestClients = <_NamedClient>[
    (name: 'androidSdkless', client: YoutubeApiClient.androidSdkless),
    (name: 'android', client: YoutubeApiClient.android),
    (name: 'ios', client: YoutubeApiClient.ios),
  ];

  /// Range size per request. YouTube's Android-client `googlevideo.com` URLs
  /// return HTTP 403 on multi-megabyte Range requests; 512 KB chunks reliably
  /// receive HTTP 206 Partial Content.
  static const _chunkSize = 512 * 1024;
  static const _minChunkSize = 256 * 1024;
  static const _chunkAttempts = 3;

  /// Ranged GETs with a bounded retry. If a 403 happens on a chunk larger than
  /// [_minChunkSize], halve the chunk size and retry once; otherwise give up
  /// on the client at once so the caller tries the next client.
  @visibleForTesting
  Future<void> fetchAudio(
    String videoId,
    Uri url,
    int total,
    IOSink sink,
    OperationCancellation? cancellation, {
    int chunkSize = _chunkSize,
  }) async {
    // Android-client URLs take a Range header; the others a `range` param.
    final rangeHeader = url.queryParameters['c']?.startsWith('ANDROID') == true;
    var received = 0;
    var failures = 0;
    var currentChunkSize = chunkSize;
    final watch = Stopwatch()..start();
    while (received < total) {
      cancellation?.throwIfCancelled();
      final to = math.min(received + currentChunkSize, total) - 1;
      final cancelToken = CancelToken();
      final cancelled = cancellation?.whenCancelled.then((_) {
        if (!cancelToken.isCancelled) cancelToken.cancel();
      });
      try {
        final response = await _streamDio.getUri<ResponseBody>(
          rangeHeader
              ? url
              : url.replace(
                  queryParameters: {
                    ...url.queryParameters,
                    'range': '$received-$to',
                  },
                ),
          options: Options(
            responseType: ResponseType.stream,
            headers: rangeHeader ? {'Range': 'bytes=$received-$to'} : null,
          ),
          cancelToken: cancelToken,
        );
        final isFullSingleSlice = received == 0 && to == total - 1;
        if (response.statusCode != HttpStatus.partialContent &&
            !(isFullSingleSlice && response.statusCode == HttpStatus.ok)) {
          throw const ParseFailure();
        }
        final before = received;
        await pipeWithStallTimeout(
          response.data!.stream.map((bytes) {
            received += bytes.length;
            return bytes;
          }),
          sink,
          cancellation,
        );
        if (received == before) throw const ParseFailure();
        failures = 0;
        final prevPct = before * 100 ~/ total;
        final pct = received * 100 ~/ total;
        if (received >= total || (pct ~/ 25) > (prevPct ~/ 25)) {
          _log(
            '$videoId: $pct% '
            '($received/$total bytes, ${watch.elapsedMilliseconds}ms)',
          );
        }
      } catch (error) {
        if (!cancelToken.isCancelled) cancelToken.cancel();
        if (error is OperationCancelledException) rethrow;
        cancellation?.throwIfCancelled();
        final status = error is DioException
            ? error.response?.statusCode
            : null;
        _log(
          '$videoId: chunk at $received failed'
          '${status == null ? '' : ' (HTTP $status)'}: ${_describe(error)}',
        );
        if (status == 403 && currentChunkSize > _minChunkSize) {
          currentChunkSize = math.max(_minChunkSize, currentChunkSize ~/ 2);
          _log(
            '$videoId: retrying at $received with smaller chunk '
            '($currentChunkSize bytes)',
          );
          continue;
        }
        if (status == 403 || ++failures >= _chunkAttempts) rethrow;
        await Future<void>.delayed(Duration(seconds: failures));
      } finally {
        unawaited(cancelled);
      }
    }
  }

  static List<StreamInfo> _selectCandidateStreams(StreamManifest manifest) {
    final candidates = <StreamInfo>[];
    final muxedMp4 = manifest.muxed
        .where(
          (stream) =>
              stream.container == StreamContainer.mp4 &&
              stream.size.totalBytes > 0,
        )
        .toList();
    if (muxedMp4.isNotEmpty) {
      candidates.add(muxedMp4.withHighestBitrate());
    }
    final audioOnly = manifest.audioOnly
        .where((stream) => stream.size.totalBytes > 0)
        .toList();
    if (audioOnly.isNotEmpty) {
      final mp4Audio = audioOnly
          .where((stream) => stream.container == StreamContainer.mp4)
          .toList();
      candidates.add(
        (mp4Audio.isNotEmpty ? mp4Audio : audioOnly).withHighestBitrate(),
      );
    }
    return candidates;
  }

  Future<bool> _runFfmpeg(
    List<String> arguments,
    File converted,
    OperationCancellation? cancellation,
  ) async {
    final runner = _ffmpegRunner;
    if (runner != null) {
      final ok = await runner(arguments, cancellation);
      cancellation?.throwIfCancelled();
      return ok && await converted.exists() && await converted.length() > 0;
    }
    final done = Completer<void>();
    final session = await FFmpegKit.executeWithArgumentsAsync(arguments, (_) {
      if (!done.isCompleted) done.complete();
    });
    unawaited(
      cancellation?.whenCancelled.then((_) {
        final sessionId = session.getSessionId();
        if (sessionId != null) {
          FFmpegKit.cancel(sessionId);
        } else {
          FFmpegKit.cancel();
        }
      }),
    );
    await done.future;
    cancellation?.throwIfCancelled();
    final code = await session.getReturnCode();
    return ReturnCode.isSuccess(code) &&
        await converted.exists() &&
        await converted.length() > 0;
  }

  Future<String> _downloadWith(
    TrackPreview track,
    File output,
    String outputName,
    _NamedClient client,
    OperationCancellation? cancellation,
  ) async {
    final watch = Stopwatch()..start();
    // Explicit client list + requireWatchPage: false avoids scraping the web
    // watch page (often bot-checked on VPN IPs) and skips silent TV retries.
    final snapshot = await _fetchManifestSnapshot(track.id, client);
    _log(
      '${track.id}: client ${client.name} manifest in '
      '${watch.elapsedMilliseconds}ms, '
      '${snapshot.muxedCount} muxed / ${snapshot.audioOnlyCount} audioOnly streams',
    );
    final candidates = snapshot.downloadCandidates;
    if (candidates.isEmpty) {
      throw const UnsupportedMediaFailure('YouTube audio stream');
    }

    for (var i = 0; i < candidates.length; i++) {
      final selected = candidates[i];
      try {
        return await _downloadStreamCandidate(
          track,
          selected,
          output,
          outputName,
          cancellation,
        );
      } on OperationCancelledException {
        rethrow;
      } catch (error) {
        if (i + 1 >= candidates.length) rethrow;
        cancellation?.throwIfCancelled();
        _log(
          '${track.id}: stream itag ${selected.tag} failed '
          '(${_describe(error)}), trying fallback stream in same manifest',
        );
      }
    }
    throw const UnsupportedMediaFailure('YouTube audio stream');
  }

  Future<String> _downloadStreamCandidate(
    TrackPreview track,
    YoutubeDownloadCandidate selected,
    File output,
    String outputName,
    OperationCancellation? cancellation,
  ) async {
    final isMuxed = selected.isMuxed;
    _log(
      '${track.id}: stream itag ${selected.tag} (${isMuxed ? 'muxed' : 'audioOnly'}), '
      '${selected.containerName}, '
      '${selected.kiloBitsPerSecond} kbit/s, '
      '${selected.totalBytes} bytes, throttled=${selected.isThrottled}',
    );
    final sourceExtension = isMuxed
        ? 'mp4'
        : (selected.isMp4Container ? 'm4a' : selected.containerName);
    final part = File('${output.path}.$sourceExtension.part');
    final converted = File('${output.path}.remux.m4a');

    try {
      if (await part.exists()) await part.delete();
      if (await converted.exists()) await converted.delete();
      final sink = part.openWrite();
      try {
        await fetchAudio(
          track.id,
          selected.url,
          selected.totalBytes,
          sink,
          cancellation,
        );
        await sink.flush();
      } finally {
        await sink.close();
      }
      cancellation?.throwIfCancelled();

      if (!isMuxed && selected.isMp4Container) {
        await part.rename(output.path);
      } else if (isMuxed) {
        if (_ffmpegRunner == null &&
            selected.isMp4Container &&
            OwlsonicNativeBridge.instance.isAvailable) {
          final rustExtracted = await OwlsonicNativeBridge.instance
              .extractMp4Audio(
                inputPath: part.path,
                outputPath: converted.path,
              );
          cancellation?.throwIfCancelled();
          if (rustExtracted &&
              await converted.exists() &&
              await converted.length() > 0) {
            await converted.rename(output.path);
            if (await part.exists()) await part.delete();
            _log('${track.id}: extracted M4A via native Rust remuxer');
            return outputName;
          }
          if (await converted.exists()) await converted.delete();
        }
        try {
          var extracted = await _runFfmpeg(
            [
              '-y',
              '-i',
              part.path,
              '-map',
              '0:a:0',
              '-vn',
              '-c:a',
              'copy',
              converted.path,
            ],
            converted,
            cancellation,
          );
          if (!extracted) {
            if (await converted.exists()) await converted.delete();
            extracted = await _runFfmpeg(
              [
                '-y',
                '-i',
                part.path,
                '-vn',
                '-c:a',
                'aac',
                '-b:a',
                '192k',
                converted.path,
              ],
              converted,
              cancellation,
            );
          }
          if (!extracted) {
            throw const UnsupportedMediaFailure('YouTube audio extraction');
          }
          await converted.rename(output.path);
          if (await part.exists()) await part.delete();
        } on MissingPluginException {
          // Platforms without FFmpegKit (e.g. Linux desktop) can still play
          // the MP4/AAC container directly.
          if (selected.isMp4Container) {
            await part.rename(output.path);
          } else {
            rethrow;
          }
        }
      } else {
        final transcoded = await _runFfmpeg(
          [
            '-y',
            '-i',
            part.path,
            '-vn',
            '-c:a',
            'aac',
            '-b:a',
            '256k',
            converted.path,
          ],
          converted,
          cancellation,
        );
        if (!transcoded) {
          throw const UnsupportedMediaFailure('YouTube audio conversion');
        }
        await converted.rename(output.path);
        if (await part.exists()) await part.delete();
      }
      return outputName;
    } catch (_) {
      if (await part.exists()) await part.delete();
      if (await converted.exists()) await converted.delete();
      rethrow;
    }
  }
}
