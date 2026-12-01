import 'dart:async';
import 'dart:io';

import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/layers/domain/repositories/track_download_completion_repository.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/usecases/queue_lyrics_resolution_use_case.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

class CompleteTrackDownloadUseCase {
  final TrackDownloadCompletionRepository repository;

  CompleteTrackDownloadUseCase(
    this.repository, {
    TrackRepository? tracks,
    QueueLyricsResolutionUseCase? queueLyrics,
    Future<void> Function(String trackId)? onDownloaded,
    String? appDir,
  }) : _tracks = tracks,
       _queueLyrics = queueLyrics,
       _onDownloaded = onDownloaded,
       _appDir = appDir;

  final TrackRepository? _tracks;
  final QueueLyricsResolutionUseCase? _queueLyrics;
  final String? _appDir;

  /// Runs after a queued (link-imported) track finished downloading, e.g. to
  /// upload it to the signed-in cloud account. Never fails the download.
  final Future<void> Function(String trackId)? _onDownloaded;

  Future<void> completeLocal({
    required String trackId,
    required String filePath,
  }) async {
    final tracks = _tracks;
    if (tracks != null && await tracks.getTrackById(trackId) == null) {
      await _deleteOrphanedFile(filePath);
      return;
    }
    try {
      await repository.completeLocal(trackId: trackId, filePath: filePath);
    } on NotFoundFailure {
      await _deleteOrphanedFile(filePath);
      return;
    }
    await _queue(trackId);
  }

  Future<bool> completeClaimed({
    required String trackId,
    required String filePath,
    required String ownerId,
    MediaLocator? media,
  }) async {
    final tracks = _tracks;
    if (tracks != null && await tracks.getTrackById(trackId) == null) {
      await _deleteOrphanedFile(filePath);
      return false;
    }
    final bool completed;
    try {
      completed = await repository.completeClaimed(
        trackId: trackId,
        filePath: filePath,
        ownerId: ownerId,
        media: media,
      );
    } on NotFoundFailure {
      await _deleteOrphanedFile(filePath);
      return false;
    }
    if (!completed) {
      await _deleteOrphanedFile(filePath);
      return false;
    }
    await _queue(trackId);
    final onDownloaded = _onDownloaded;
    if (onDownloaded != null) {
      unawaited(
        Future.sync(() => onDownloaded(trackId)).catchError((Object _) {}),
      );
    }
    return true;
  }

  Future<void> _deleteOrphanedFile(String filePath) async {
    if (filePath.isEmpty) return;
    final tracks = _tracks;
    if (tracks != null) {
      try {
        final existingTracks = await tracks.getTracks();
        if (existingTracks.any((track) => track.filePath == filePath)) {
          return;
        }
      } catch (_) {}
    }

    final candidates = <String>{filePath};
    if (!p.isAbsolute(filePath)) {
      final root = _appDir;
      if (root != null && root.isNotEmpty) {
        candidates.add(p.join(root, filePath));
      } else {
        try {
          final docs = await getApplicationDocumentsDirectory();
          candidates.add(p.join(docs.path, filePath));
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

  Future<void> _queue(String trackId) async {
    final tracks = _tracks;
    if (tracks == null) return;
    final track = await tracks.getTrackById(trackId);
    if (track == null) return;
    try {
      await _queueLyrics?.call(track);
    } catch (error, stackTrace) {
      await AppLogger.log(
        '[CompleteTrackDownloadUseCase] Lyrics queue failed for $trackId: '
        '$error, stackTrace: $stackTrace',
      );
    }
  }
}
