import 'package:owlsonic/layers/domain/entities/cloud/cloud_sync_events.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';

/// One entry of a mixed playlist: a Library track, a saved song, or a saved
/// song that is no longer in the Library ([external] null).
class MixedPlaylistEntry {
  const MixedPlaylistEntry({required this.ref, this.external});

  final CloudPlaylistEntryRef ref;
  final ExternalItem? external;

  bool get isUnavailable => ref.isExternal && external == null;
}

/// Domain port for songs saved to the account's Library without OwlSonic audio.
abstract interface class ExternalLibraryPort {
  bool get isAvailable;

  Stream<List<ExternalItem>> watch();

  Future<ExternalItem> save({
    required String provider,
    required String providerTrackId,
    required String title,
    String? artistName,
    String? albumTitle,
    int? durationMs,
    String? artworkUrl,
  });

  Future<ExternalItem> saveSharedAsset(String assetId);

  Future<ExternalItem> like({
    required String provider,
    required String providerTrackId,
    required String title,
    String? artistName,
    String? albumTitle,
    int? durationMs,
    String? artworkUrl,
  });

  Future<ExternalItem> unlike(String itemId);

  Future<ExternalItem> setFavorite(String itemId, bool favorite);

  Future<void> remove(String itemId);

  Future<void> addToPlaylist(String playlistId, String externalItemId);
}

/// Domain port for mixed cloud playlists containing both Library tracks and
/// saved external songs.
abstract interface class MixedPlaylistPort {
  Stream<List<MixedPlaylistEntry>> watch(String playlistId);

  Future<void> reorder(String playlistId, List<String> orderedItemIds);

  Future<void> removeEntry(String playlistId, String itemId);
}

/// Domain port for OwlSonic 2.0 Home feed and catalog stream resolution used by
/// presentation cubits and screens.
abstract interface class OwlSonic2ClientPort {
  Future<HomeFeed> home({String? region});

  Future<SectionPage> homeSection(
    String sectionId, {
    int limit = 20,
    String? cursor,
    String? region,
  });

  Future<ResolveResult> resolve({
    required String provider,
    required String providerTrackId,
    String? catalogTrackId,
    List<String>? supportedContainers,
  });
}
