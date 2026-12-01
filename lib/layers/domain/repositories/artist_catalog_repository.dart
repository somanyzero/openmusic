import 'package:owlsonic/layers/domain/entities/artist_catalog_details.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';

abstract interface class ArtistCatalogRepository {
  /// Resolves the canonical artist profile, popular tracks, and full album/EP
  /// discography without downloading any audio files.
  Future<ArtistCatalogDetails?> resolveArtist({
    String? artistName,
    Track? seedTrack,
  });
}
