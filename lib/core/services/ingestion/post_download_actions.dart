import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';

/// Captures the provider claim while the downloaded track still has its
/// provider identity, before a cloud upload can replace its local row.
class PostDownloadActions {
  const PostDownloadActions({
    required Future<Track?> Function(String trackId) loadTrack,
    required Future<void> Function(Track track) contribute,
    required Future<void> Function(String trackId) uploadToLibrary,
  }) : _loadTrack = loadTrack,
       _contribute = contribute,
       _uploadToLibrary = uploadToLibrary;

  final Future<Track?> Function(String trackId) _loadTrack;
  final Future<void> Function(Track track) _contribute;
  final Future<void> Function(String trackId) _uploadToLibrary;

  Future<void> run(String trackId) async {
    try {
      final track = await _loadTrack(trackId);
      if (track != null) await _contribute(track);
    } catch (error, stackTrace) {
      await AppLogger.warning(
        'Could not queue downloaded audio for sharing.',
        operation: 'ingestion.post_download',
        error: error,
        stackTrace: stackTrace,
      );
    }
    try {
      await _uploadToLibrary(trackId);
    } catch (error, stackTrace) {
      await AppLogger.warning(
        'Could not upload downloaded track to cloud library.',
        operation: 'owlsonic.post_download_upload',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}
