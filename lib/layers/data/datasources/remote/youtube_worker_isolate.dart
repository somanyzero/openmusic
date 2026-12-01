import 'dart:async';
import 'dart:isolate';

import 'package:owlsonic/core/services/audio_player/ranged_provider_audio_source.dart';
import 'package:owlsonic/layers/domain/entities/resolved_track_input.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

class YoutubeDownloadCandidate {
  const YoutubeDownloadCandidate({
    required this.tag,
    required this.isMuxed,
    required this.containerName,
    required this.isMp4Container,
    required this.kiloBitsPerSecond,
    required this.totalBytes,
    required this.isThrottled,
    required this.url,
  });

  final int tag;
  final bool isMuxed;
  final String containerName;
  final bool isMp4Container;
  final int kiloBitsPerSecond;
  final int totalBytes;
  final bool isThrottled;
  final Uri url;
}

class YoutubeManifestSnapshot {
  const YoutubeManifestSnapshot({
    required this.muxedCount,
    required this.audioOnlyCount,
    required this.muxedOffered,
    required this.audioOnlyOffered,
    required this.downloadCandidates,
  });

  final int muxedCount;
  final int audioOnlyCount;
  final List<OfferedAudioStream> muxedOffered;
  final List<OfferedAudioStream> audioOnlyOffered;
  final List<YoutubeDownloadCandidate> downloadCandidates;
}

/// Persistent background isolate running all [YoutubeExplode] HTML/JSON/JS-cipher
/// parsing off the main UI isolate while keeping the decipher script cache warm.
class YoutubeWorkerIsolate {
  SendPort? _commandPort;
  ReceivePort? _responsePort;
  Isolate? _isolate;
  Future<SendPort>? _starting;
  int _nextId = 0;
  final _pending = <int, Completer<Object?>>{};
  bool _closed = false;

  Future<SendPort> _ensureStarted() {
    if (_closed) throw StateError('YoutubeWorkerIsolate is closed');
    final existing = _commandPort;
    if (existing != null) return Future.value(existing);
    final starting = _starting;
    if (starting != null) return starting;

    final completer = Completer<SendPort>();
    _starting = completer.future;

    final receive = ReceivePort('youtube-worker-responses');
    _responsePort = receive;
    receive.listen((message) {
      if (message is SendPort) {
        _commandPort = message;
        if (!completer.isCompleted) completer.complete(message);
        return;
      }
      if (message is _WorkerReply) {
        final waiter = _pending.remove(message.id);
        if (waiter == null || waiter.isCompleted) return;
        if (message.error != null) {
          waiter.completeError(
            message.error!,
            message.stackTrace ?? StackTrace.current,
          );
        } else {
          waiter.complete(message.value);
        }
      }
    });

    Isolate.spawn(
      _workerEntryPoint,
      receive.sendPort,
      debugName: 'YoutubeExplodeWorker',
    ).then(
      (isolate) {
        if (_closed) {
          isolate.kill(priority: Isolate.immediate);
          return;
        }
        _isolate = isolate;
      },
      onError: (Object error, StackTrace stackTrace) {
        _starting = null;
        receive.close();
        _responsePort = null;
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
      },
    );

    return completer.future;
  }

  Future<T> _call<T>(_WorkerRequest request) async {
    final port = await _ensureStarted();
    final id = ++_nextId;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    port.send(_WorkerEnvelope(id, request));
    return (await completer.future) as T;
  }

  Future<Video> getVideo(String input, Duration timeout) =>
      _call<Video>(_GetVideoRequest(input, timeout));

  Future<ResolvedTrackInput> resolvePlaylist(String input, Duration timeout) =>
      _call<ResolvedTrackInput>(_ResolvePlaylistRequest(input, timeout));

  Future<List<Video>> search(String query, int limit, Duration timeout) =>
      _call<List<Video>>(_SearchRequest(query, limit, timeout));

  Future<YoutubeManifestSnapshot> getManifest(
    String videoId,
    String clientName,
    Duration timeout,
  ) => _call<YoutubeManifestSnapshot>(
    _GetManifestRequest(videoId, clientName, timeout),
  );

  void close() {
    if (_closed) return;
    _closed = true;
    _commandPort?.send(null);
    _commandPort = null;
    _starting = null;
    _responsePort?.close();
    _responsePort = null;
    _isolate?.kill(priority: Isolate.beforeNextEvent);
    _isolate = null;
    for (final waiter in _pending.values) {
      if (!waiter.isCompleted) {
        waiter.completeError(StateError('YoutubeWorkerIsolate closed'));
      }
    }
    _pending.clear();
  }
}

sealed class _WorkerRequest {
  const _WorkerRequest();
}

final class _GetVideoRequest extends _WorkerRequest {
  const _GetVideoRequest(this.input, this.timeout);
  final String input;
  final Duration timeout;
}

final class _ResolvePlaylistRequest extends _WorkerRequest {
  const _ResolvePlaylistRequest(this.input, this.timeout);
  final String input;
  final Duration timeout;
}

final class _SearchRequest extends _WorkerRequest {
  const _SearchRequest(this.query, this.limit, this.timeout);
  final String query;
  final int limit;
  final Duration timeout;
}

final class _GetManifestRequest extends _WorkerRequest {
  const _GetManifestRequest(this.videoId, this.clientName, this.timeout);
  final String videoId;
  final String clientName;
  final Duration timeout;
}

final class _WorkerEnvelope {
  const _WorkerEnvelope(this.id, this.request);
  final int id;
  final _WorkerRequest request;
}

final class _WorkerReply {
  const _WorkerReply.ok(this.id, this.value)
    : error = null,
      stackTrace = null;
  const _WorkerReply.err(this.id, this.error, this.stackTrace) : value = null;

  final int id;
  final Object? value;
  final Object? error;
  final StackTrace? stackTrace;
}

YoutubeApiClient _clientByName(String name) => switch (name) {
  'androidSdkless' => YoutubeApiClient.androidSdkless,
  'android' => YoutubeApiClient.android,
  'ios' => YoutubeApiClient.ios,
  _ => YoutubeApiClient.androidSdkless,
};

OfferedAudioStream _toOffered(StreamInfo stream) => OfferedAudioStream(
  url: stream.url,
  totalBytes: stream.size.totalBytes,
  isMp4Audio: stream.container == StreamContainer.mp4,
  bitrate: stream.bitrate.bitsPerSecond,
  usesRangeHeader:
      stream.url.queryParameters['c']?.startsWith('ANDROID') == true,
  isThrottled: stream.isThrottled,
);

YoutubeDownloadCandidate _toDownloadCandidate(StreamInfo stream) =>
    YoutubeDownloadCandidate(
      tag: stream.tag,
      isMuxed: stream is MuxedStreamInfo,
      containerName: stream.container.name,
      isMp4Container: stream.container == StreamContainer.mp4,
      kiloBitsPerSecond: stream.bitrate.kiloBitsPerSecond.round(),
      totalBytes: stream.size.totalBytes,
      isThrottled: stream.isThrottled,
      url: stream.url,
    );

List<YoutubeDownloadCandidate> _selectCandidates(StreamManifest manifest) {
  final candidates = <YoutubeDownloadCandidate>[];
  final muxedMp4 = manifest.muxed
      .where(
        (stream) =>
            stream.container == StreamContainer.mp4 &&
            stream.size.totalBytes > 0,
      )
      .toList();
  if (muxedMp4.isNotEmpty) {
    candidates.add(_toDownloadCandidate(muxedMp4.withHighestBitrate()));
  }
  final audioOnly = manifest.audioOnly
      .where((stream) => stream.size.totalBytes > 0)
      .toList();
  if (audioOnly.isNotEmpty) {
    final mp4Audio = audioOnly
        .where((stream) => stream.container == StreamContainer.mp4)
        .toList();
    candidates.add(
      _toDownloadCandidate(
        (mp4Audio.isNotEmpty ? mp4Audio : audioOnly).withHighestBitrate(),
      ),
    );
  }
  return candidates;
}

TrackPreview _previewFromVideo(Video video) => TrackPreview(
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

void _workerEntryPoint(SendPort mainPort) {
  final commands = ReceivePort();
  mainPort.send(commands.sendPort);
  final youtube = YoutubeExplode();

  commands.listen((raw) {
    if (raw == null) {
      try {
        youtube.close();
      } catch (_) {}
      commands.close();
      Isolate.current.kill(priority: Isolate.beforeNextEvent);
      return;
    }
    if (raw is! _WorkerEnvelope) return;
    unawaited(() async {
      try {
        final Object result = switch (raw.request) {
          _GetVideoRequest(:final input, :final timeout) =>
            await youtube.videos.get(input).timeout(timeout),
          _ResolvePlaylistRequest(:final input, :final timeout) =>
            await _handlePlaylist(youtube, input, timeout),
          _SearchRequest(:final query, :final limit, :final timeout) =>
            (await youtube.search.search(query).timeout(timeout))
                .where((v) => !v.isLive)
                .take(limit)
                .toList(growable: false),
          _GetManifestRequest(
            :final videoId,
            :final clientName,
            :final timeout,
          ) =>
            await _handleManifest(youtube, videoId, clientName, timeout),
        };
        mainPort.send(_WorkerReply.ok(raw.id, result));
      } catch (error, stackTrace) {
        mainPort.send(_WorkerReply.err(raw.id, error, stackTrace));
      }
    }());
  });
}

Future<ResolvedTrackInput> _handlePlaylist(
  YoutubeExplode youtube,
  String input,
  Duration timeout,
) async {
  final playlist = await youtube.playlists.get(input).timeout(timeout);
  final previews = <TrackPreview>[];
  final issues = <TrackResolutionIssue>[];
  await for (final video
      in youtube.playlists.getVideos(playlist.id).timeout(timeout)) {
    if (video.isLive) {
      issues.add(
        TrackResolutionIssue(
          label: video.title,
          reason: TrackResolutionIssueReason.unsupported,
        ),
      );
      continue;
    }
    previews.add(_previewFromVideo(video));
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

Future<YoutubeManifestSnapshot> _handleManifest(
  YoutubeExplode youtube,
  String videoId,
  String clientName,
  Duration timeout,
) async {
  final manifest = await youtube.videos.streams
      .getManifest(
        videoId,
        ytClients: [_clientByName(clientName)],
        requireWatchPage: false,
      )
      .timeout(timeout);
  return YoutubeManifestSnapshot(
    muxedCount: manifest.muxed.length,
    audioOnlyCount: manifest.audioOnly.length,
    muxedOffered: [for (final s in manifest.muxed) _toOffered(s)],
    audioOnlyOffered: [for (final s in manifest.audioOnly) _toOffered(s)],
    downloadCandidates: _selectCandidates(manifest),
  );
}
