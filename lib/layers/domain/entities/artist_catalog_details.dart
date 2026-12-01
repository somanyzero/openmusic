import 'package:equatable/equatable.dart';
import 'package:owlsonic/layers/domain/entities/album_details.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';

class ArtistAlbumSummary extends Equatable {
  const ArtistAlbumSummary({
    required this.id,
    required this.title,
    required this.artist,
    this.artworkUrl,
    this.releaseYear,
    this.trackCount,
    this.isSingle = false,
  });

  /// Prefixed catalog identifier, e.g. `itunes:1440873068` or `deezer:12345`.
  final String id;
  final String title;
  final String artist;
  final String? artworkUrl;
  final int? releaseYear;
  final int? trackCount;
  final bool isSingle;

  @override
  List<Object?> get props => [
    id,
    title,
    artist,
    artworkUrl,
    releaseYear,
    trackCount,
    isSingle,
  ];
}

class ArtistCatalogDetails extends Equatable {
  const ArtistCatalogDetails({
    required this.id,
    required this.name,
    this.imageUrl,
    this.genre,
    this.popularTracks = const [],
    this.albums = const [],
    this.libraryTracks = const [],
    this.localArtistId,
  });

  final String id;
  final String name;
  final String? imageUrl;
  final String? genre;
  final List<AlbumTrackItem> popularTracks;
  final List<ArtistAlbumSummary> albums;
  final List<Track> libraryTracks;
  final String? localArtistId;

  @override
  List<Object?> get props => [
    id,
    name,
    imageUrl,
    genre,
    popularTracks,
    albums,
    libraryTracks,
    localArtistId,
  ];
}
