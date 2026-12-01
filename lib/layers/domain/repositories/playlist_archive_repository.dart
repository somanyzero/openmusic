import 'package:owlsonic/layers/domain/entities/playlist_smart_cleanup.dart';

/// Persists system-archived playlist tracks (separate from user playlists)
/// and dismissed Smart Cleanup recommendations, scoped to the active account.
abstract interface class PlaylistArchiveRepository {
  Future<ArchivedPlaylistTrack> archiveTrack({
    required String playlistId,
    required String playlistName,
    required String trackId,
    required CleanupReason reason,
    String? reasonDetail,
  });

  Future<List<ArchivedPlaylistTrack>> getArchivedTracks();

  Stream<List<ArchivedPlaylistTrack>> watchArchivedTracks();

  Future<void> deleteArchivedTrack(String archiveId);

  Future<void> dismissSuggestion({
    required String playlistId,
    required String itemKey,
    required CleanupReason reason,
  });

  Future<Set<String>> getDismissedKeys(String playlistId);
}
