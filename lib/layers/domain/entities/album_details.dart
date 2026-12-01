import 'package:equatable/equatable.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';

class AlbumTrackItem extends Equatable {
  const AlbumTrackItem({
    required this.id,
    required this.trackNumber,
    this.discNumber = 1,
    required this.title,
    required this.artist,
    required this.duration,
    this.localTrack,
  });

  final String id;
  final int trackNumber;
  final int discNumber;
  final String title;
  final String artist;
  final Duration duration;

  /// Non-null when this album track already exists in the user's library.
  final Track? localTrack;

  bool get isInLibrary => localTrack != null;

  AlbumTrackItem copyWith({Track? localTrack, bool clearLocalTrack = false}) =>
      AlbumTrackItem(
        id: id,
        trackNumber: trackNumber,
        discNumber: discNumber,
        title: title,
        artist: artist,
        duration: duration,
        localTrack: clearLocalTrack ? null : (localTrack ?? this.localTrack),
      );

  @override
  List<Object?> get props => [
    id,
    trackNumber,
    discNumber,
    title,
    artist,
    duration,
    localTrack?.id,
    localTrack?.filePath,
  ];
}

class AlbumDetails extends Equatable {
  const AlbumDetails({
    required this.id,
    required this.title,
    required this.artist,
    required this.tracks,
    this.artworkUrl,
    this.releaseYear,
    this.seedTrackId,
  });

  final String id;
  final String title;
  final String artist;
  final String? artworkUrl;
  final int? releaseYear;
  final List<AlbumTrackItem> tracks;
  final String? seedTrackId;

  Duration get totalDuration =>
      tracks.fold(Duration.zero, (sum, item) => sum + item.duration);

  @override
  List<Object?> get props => [
    id,
    title,
    artist,
    artworkUrl,
    releaseYear,
    tracks,
    seedTrackId,
  ];
}
