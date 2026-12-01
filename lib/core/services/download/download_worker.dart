import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/core/telemetry/analytics_tracker.dart';
import 'package:owlsonic/core/services/download/download_failure_classifier.dart';
import 'package:owlsonic/core/services/track_source_resolver.dart';
import 'package:owlsonic/core/services/task_lease.dart';
import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/layers/domain/entities/download_track_task.dart';
import 'package:owlsonic/layers/domain/entities/operation_cancellation.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/repositories/download_task_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_source.dart';
import 'package:owlsonic/layers/domain/usecases/complete_track_download_use_case.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

class DownloadWorker {
  final DownloadTaskRepository downloadRepository;
  final TrackSourceResolver trackResolver;
  final CompleteTrackDownloadUseCase completeDownload;
  final AnalyticsTracker analytics;

  /// Title and artist for file names when the source is not re-resolved.
  final TrackRepository? trackRepository;

  /// Optional base directory for relative download paths.
  final String? appDir;

  /// Called after a track's file was stored (the audio is complete on disk).
  /// A failure here never affects the download.
  final Future<void> Function(String trackId)? onDownloaded;

  /// A failure with one of these codes is temporary (a bot check on this
  /// network, no connection, a rate limit): the task goes back to the queue
  /// on its own after [retryFailedAfter], checked every [retryCheckInterval]
  /// while the queue is idle.
  static const temporaryFailureCodes = DownloadFailureClassifier.retryableCodes;
  final Duration retryFailedAfter;
  final Duration retryCheckInterval;
  DateTime? _lastRetryCheck;
  final String _ownerId;

  bool _isRunning = false;
  Future<void>? _processing;
  OperationCancellation? _inFlightCancellation;
  Completer<void>? _stopSignal;

  DownloadWorker({
    required this.downloadRepository,
    required this.trackResolver,
    required this.completeDownload,
    this.analytics = const NoopAnalyticsTracker(),
    this.trackRepository,
    this.appDir,
    this.onDownloaded,
    this.retryFailedAfter = const Duration(minutes: 20),
    this.retryCheckInterval = const Duration(minutes: 1),
    String? ownerId,
  }) : _ownerId = ownerId ?? const Uuid().v4();

  Future<void> startProcessing() {
    final active = _processing;
    if (active != null) return active;
    _isRunning = true;
    final stopSignal = Completer<void>();
    _stopSignal = stopSignal;
    final processing = _processQueue();
    _processing = processing;
    return processing.whenComplete(() {
      if (!stopSignal.isCompleted) stopSignal.complete();
      if (identical(_stopSignal, stopSignal)) _stopSignal = null;
      if (identical(_processing, processing)) _processing = null;
      _isRunning = false;
    });
  }

  Future<void> stop() async {
    _isRunning = false;
    _inFlightCancellation?.cancel();
    final stopSignal = _stopSignal;
    if (stopSignal != null && !stopSignal.isCompleted) {
      stopSignal.complete();
    }
    final active = _processing;
    if (active != null) {
      await active.catchError((Object _) {});
    }
  }

  Future<void> _waitInterruptibly(Duration duration) async {
    if (!_isRunning) return;
    final stopSignal = _stopSignal;
    if (stopSignal == null) {
      await Future<void>.delayed(duration);
      return;
    }
    await Future.any<void>([Future<void>.delayed(duration), stopSignal.future]);
  }

  Future<void> _deleteOrphanedFile(String? downloadedPath) async {
    if (downloadedPath == null || downloadedPath.isEmpty) return;
    try {
      final tracks = await trackRepository?.getTracks().catchError(
        (Object _) => const <Track>[],
      );
      if (tracks != null &&
          tracks.any((track) => track.filePath == downloadedPath)) {
        return;
      }
    } catch (_) {}

    final candidates = <String>{downloadedPath};
    if (!p.isAbsolute(downloadedPath)) {
      final root = appDir;
      if (root != null && root.isNotEmpty) {
        candidates.add(p.join(root, downloadedPath));
      } else {
        try {
          final docs = await getApplicationDocumentsDirectory();
          candidates.add(p.join(docs.path, downloadedPath));
        } catch (_) {}
      }
    }
    for (final candidate in candidates) {
      try {
        final file = File(candidate);
        if (await file.exists()) {
          await file.delete();
        }
      } catch (_) {}
    }
  }

  Future<void> _requeueTemporaryFailures() async {
    final now = DateTime.now();
    final last = _lastRetryCheck;
    if (last != null && now.difference(last) < retryCheckInterval) return;
    _lastRetryCheck = now;
    try {
      await downloadRepository.requeueFailed(
        codes: temporaryFailureCodes,
        failedBefore: now.subtract(retryFailedAfter),
      );
    } catch (error, stackTrace) {
      if (!_isRunning) return;
      await AppLogger.warning(
        'Could not re-queue temporarily failed downloads.',
        operation: 'download_worker.requeue_failed',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<TrackPreview?> _directPreview(
    TrackSource source,
    DownloadTrackTask task,
    Track? track,
  ) async {
    if (source is! DirectDownloadSource) return null;
    final artists = track?.artists.map((artist) => artist.name).join(', ');
    return (source as DirectDownloadSource).previewForDownload(
      task.originalUrl,
      title: track?.title,
      artist: artists == null || artists.isEmpty ? null : artists,
    );
  }

  Future<TrackPreview> _resolvedPreview(
    TrackSource source,
    DownloadTrackTask task,
  ) async {
    final resolved = await source.resolve(task.originalUrl);
    return resolved.tracks.firstWhere(
      (preview) => preview.id == task.trackId,
      orElse: () => resolved.firstTrack,
    );
  }

  TrackSource? _tryResolveByType(SourceType type) {
    try {
      return trackResolver.resolveByType(type);
    } on UnsupportedSourceFailure {
      return null;
    }
  }

  Future<({String filePath, MediaLocator? media})> _downloadWithFallback(
    TrackSource source,
    TrackPreview preview,
    Track? track,
    OperationCancellation cancellation,
  ) async {
    try {
      final filePath = await source.download(
        preview,
        cancellation: cancellation,
      );
      return (
        filePath: filePath,
        media: track?.source.media == null ? preview.media : null,
      );
    } catch (error, stackTrace) {
      cancellation.throwIfCancelled();
      final failure = failureFromException(error);
      final retryableOrUnavailable =
          failure is YouTubeFailure ||
          failure is RemoteAccessFailure ||
          failure is RemoteServiceFailure ||
          failure is RateLimitFailure ||
          failure is NetworkFailure ||
          failure is NotFoundFailure ||
          failure is UnsupportedMediaFailure;
      if (!retryableOrUnavailable || track == null) {
        Error.throwWithStackTrace(error, stackTrace);
      }

      // Bidirectional cross-source & multi-candidate fallback:
      // 1) SoundCloud direct failed (Go+ preview, blocked, DRM HLS, 403) -> try YouTube.
      // 2) YouTube failed without an IP-wide bot check (e.g. age-restricted /
      //    removed video for a Spotify or SoundCloud Go+ track) -> try next
      //    matching YouTube upload first.
      // 3) YouTube failed or bot-checked -> try a full-length free SoundCloud
      //    upload (for direct YouTube, Spotify, and SoundCloud Go+ tracks).
      if (source.sourceType == SourceType.youtube) {
        final isIpBotCheck = failure is YouTubeFailure && failure.botCheck;
        if (!isIpBotCheck &&
            (track.source.type == SourceType.spotify ||
                track.source.type == SourceType.soundcloud)) {
          final failedVideoId = preview.media?.type == SourceType.youtube
              ? preview.media!.id
              : preview.id;
          final originSource =
              _tryResolveByType(track.source.type) ??
              _tryResolveByType(SourceType.spotify);
          final youtubeSource = _tryResolveByType(SourceType.youtube);
          if (originSource is TrackYoutubeAlternateFallback &&
              youtubeSource != null) {
            final altYoutube =
                await (originSource as TrackYoutubeAlternateFallback)
                    .findAlternateYoutube(
                      track,
                      excludedVideoIds: {failedVideoId},
                    );
            if (altYoutube != null && altYoutube.id != failedVideoId) {
              cancellation.throwIfCancelled();
              try {
                final altPath = await youtubeSource.download(
                  altYoutube,
                  cancellation: cancellation,
                );
                return (
                  filePath: altPath,
                  media: MediaLocator(
                    type: SourceType.youtube,
                    id: altYoutube.id,
                    url: altYoutube.originalUrl,
                  ),
                );
              } catch (_) {
                cancellation.throwIfCancelled();
                // Fall through to SoundCloud fallback below.
              }
            }
          }
        }
      }

      TrackPreview? alternate;
      if (source.sourceType == SourceType.soundcloud &&
          track.source.type == SourceType.soundcloud) {
        final soundcloud = _tryResolveByType(SourceType.soundcloud);
        if (soundcloud is TrackAudioFallback) {
          alternate = await (soundcloud as TrackAudioFallback).findFallback(
            track,
          );
        }
      } else if (source.sourceType == SourceType.youtube &&
          (track.source.type == SourceType.youtube ||
              (track.source.type == SourceType.spotify &&
                  track.source.media?.type == SourceType.youtube) ||
              (track.source.type == SourceType.soundcloud &&
                  track.source.media?.type == SourceType.youtube))) {
        final spotify = _tryResolveByType(SourceType.spotify);
        if (spotify is TrackAudioFallback) {
          alternate = await (spotify as TrackAudioFallback).findFallback(track);
        }
      }

      if (alternate == null || alternate.source == source.sourceType) {
        Error.throwWithStackTrace(error, stackTrace);
      }
      cancellation.throwIfCancelled();
      final alternateSource = _tryResolveByType(alternate.source);
      if (alternateSource == null) {
        Error.throwWithStackTrace(error, stackTrace);
      }
      try {
        final filePath = await alternateSource.download(
          alternate,
          cancellation: cancellation,
        );
        return (
          filePath: filePath,
          media: MediaLocator(
            type: alternate.source,
            id: alternate.id,
            url: alternate.originalUrl,
          ),
        );
      } catch (altError, altStack) {
        cancellation.throwIfCancelled();
        if (source.sourceType == SourceType.soundcloud &&
            alternate.source == SourceType.youtube) {
          final altFailure = failureFromException(altError);
          final isIpBotCheck =
              altFailure is YouTubeFailure && altFailure.botCheck;
          if (!isIpBotCheck) {
            final originSource =
                _tryResolveByType(SourceType.soundcloud) ??
                _tryResolveByType(SourceType.spotify);
            if (originSource is TrackYoutubeAlternateFallback) {
              final nextYoutube =
                  await (originSource as TrackYoutubeAlternateFallback)
                      .findAlternateYoutube(
                        track,
                        excludedVideoIds: {alternate.id},
                      );
              if (nextYoutube != null && nextYoutube.id != alternate.id) {
                cancellation.throwIfCancelled();
                try {
                  final nextPath = await alternateSource.download(
                    nextYoutube,
                    cancellation: cancellation,
                  );
                  return (
                    filePath: nextPath,
                    media: MediaLocator(
                      type: SourceType.youtube,
                      id: nextYoutube.id,
                      url: nextYoutube.originalUrl,
                    ),
                  );
                } catch (_) {
                  cancellation.throwIfCancelled();
                }
              }
            }
          }
          final spotify = _tryResolveByType(SourceType.spotify);
          if (spotify is TrackAudioFallback) {
            final freeSc = await (spotify as TrackAudioFallback).findFallback(
              track,
            );
            if (freeSc != null &&
                freeSc.source == SourceType.soundcloud &&
                freeSc.id != track.id) {
              cancellation.throwIfCancelled();
              final scSource = _tryResolveByType(SourceType.soundcloud);
              if (scSource != null) {
                final scPath = await scSource.download(
                  freeSc,
                  cancellation: cancellation,
                );
                return (
                  filePath: scPath,
                  media: MediaLocator(
                    type: SourceType.soundcloud,
                    id: freeSc.id,
                    url: freeSc.originalUrl,
                  ),
                );
              }
            }
          }
        }
        Error.throwWithStackTrace(altError, altStack);
      }
    }
  }

  Future<void> _processQueue() async {
    while (_isRunning) {
      DownloadTrackTask? task;
      OperationCancellation? cancellation;
      String? downloadedPath;
      try {
        // Claiming includes the status transition. There is deliberately no
        // separate get-then-mark sequence (TOCTOU race).
        task = await downloadRepository.claimNext(ownerId: _ownerId);
        if (task == null) {
          if (!_isRunning) break;
          await _requeueTemporaryFailures();
          await _waitInterruptibly(const Duration(seconds: 2));
          continue;
        }
        cancellation = OperationCancellation();
        _inFlightCancellation = cancellation;
        if (!_isRunning) {
          cancellation.cancel();
        }
        final source = trackResolver.resolveByUrl(task.originalUrl);
        final heartbeat = LeaseHeartbeat(
          interval: TaskLeasePolicy.heartbeatInterval,
          renew: () => downloadRepository.renewLease(
            trackId: task!.trackId,
            ownerId: _ownerId,
          ),
        );
        final result = await heartbeat.run(task.trackId, () async {
          final track = await trackRepository
              ?.getTrackById(task!.trackId)
              .catchError((Object _) => null);
          final preview =
              await _directPreview(source, task!, track) ??
              await _resolvedPreview(source, task!);
          cancellation!.throwIfCancelled();
          final downloaded = await _downloadWithFallback(
            source,
            preview,
            track,
            cancellation,
          );
          downloadedPath = downloaded.filePath;
          return downloaded;
        });
        cancellation.throwIfCancelled();
        final completed = await completeDownload.completeClaimed(
          trackId: task.trackId,
          filePath: result.filePath,
          ownerId: _ownerId,
          media: result.media,
        );
        if (!completed) {
          await _deleteOrphanedFile(downloadedPath);
          downloadedPath = null;
          throw TaskLeaseLostException(task.trackId);
        }
        downloadedPath = null;
        unawaited(
          Future.sync(
            () => analytics.logEvent('offline_download_completed'),
          ).catchError((Object _) {}),
        );
        final notify = onDownloaded;
        if (notify != null) {
          final completedTrackId = task.trackId;
          unawaited(
            Future.sync(
              () => notify(completedTrackId),
            ).catchError((Object _) {}),
          );
        }
      } catch (e, st) {
        if (downloadedPath != null) {
          await _deleteOrphanedFile(downloadedPath);
          downloadedPath = null;
        }
        final isCancelledOrLeaseLost =
            !_isRunning ||
            cancellation?.isCancelled == true ||
            e is OperationCancelledException ||
            e is TaskLeaseLostException ||
            (e is DioException && e.type == DioExceptionType.cancel);

        if (isCancelledOrLeaseLost) {
          await AppLogger.warning(
            '[DownloadWorker] Cancelled or lost lease for ${task?.trackId}',
            operation: 'download_worker.process',
            error: e,
            stackTrace: st,
          );
        } else {
          final failure = failureFromException(e);
          if (failure is UnknownFailure) {
            await AppLogger.captureException(
              e,
              st,
              operation: 'download_worker.process',
              message: 'Download worker failed unexpectedly',
            );
          } else {
            await AppLogger.warning(
              '[DownloadWorker] Error processing ${task?.trackId}',
              operation: 'download_worker.process',
              error: e,
              stackTrace: st,
            );
          }
        }

        if (task != null) {
          final trackId = task.trackId;
          try {
            if (isCancelledOrLeaseLost) {
              await downloadRepository.releaseLease(
                trackId: trackId,
                ownerId: _ownerId,
              );
            } else {
              await downloadRepository.markFailed(
                trackId: trackId,
                ownerId: _ownerId,
                failure: DownloadFailureClassifier.classify(
                  e,
                  st,
                  trackId: trackId,
                  originalUrl: task.originalUrl,
                ),
              );
            }
          } catch (error, stackTrace) {
            if (_isRunning) {
              await AppLogger.captureException(
                error,
                stackTrace,
                operation: 'download_worker.terminal_update',
                message: 'Download worker could not save terminal state',
              );
            }
          }
        }
        if (_isRunning && !isCancelledOrLeaseLost) {
          await _waitInterruptibly(const Duration(seconds: 5));
        }
      } finally {
        if (identical(_inFlightCancellation, cancellation)) {
          _inFlightCancellation = null;
        }
      }
    }
  }
}
