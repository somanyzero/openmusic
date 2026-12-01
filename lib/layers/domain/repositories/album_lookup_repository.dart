import 'package:owlsonic/layers/domain/entities/album_details.dart';
import 'package:owlsonic/layers/domain/entities/artist_catalog_details.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';

abstract interface class AlbumLookupRepository {
  /// Resolves the official album (or single/EP) containing [seedTrack] along
  /// with its full ordered tracklist without downloading any audio files.
  Future<AlbumDetails?> resolveForTrack(Track seedTrack);

  /// Loads the full ordered tracklist for an [ArtistAlbumSummary] selected on
  /// an artist's discography page without downloading any audio files.
  Future<AlbumDetails?> resolveBySummary(ArtistAlbumSummary summary);
}
