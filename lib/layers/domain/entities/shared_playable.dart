import 'package:equatable/equatable.dart';
import 'package:owlsonic/layers/domain/entities/artist.dart';
import 'package:owlsonic/layers/domain/entities/playable_ref.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';

/// What the app shows for a provider song that plays from its verified shared
/// stream. It is display data only; the audio is resolved from the provider
/// identity every time it is needed and the signed URL is never kept.
class SharedPlayable extends Equatable {
  const SharedPlayable({
    required this.provider,
    required this.providerTrackId,
    required this.title,
    this.artists = const [],
    this.album,
    this.duration,
    this.artworkUrl,
  });

  final String provider;
  final String providerTrackId;
  final String title;
  final List<String> artists;
  final String? album;
  final Duration? duration;
  final String? artworkUrl;

  /// A shared audio asset addressed by its own id (the identity Home and Wave
  /// return). It needs no provider identity and no saved Library item.
  const SharedPlayable.asset({
    required String assetId,
    required this.title,
    this.artists = const [],
    this.album,
    this.duration,
    this.artworkUrl,
  }) : provider = '',
       providerTrackId = assetId;

  /// True for a shared asset (see [SharedPlayable.asset]).
  bool get isAsset => provider.isEmpty;

  PlayableRef get ref => isAsset
      ? SharedAssetRef(providerTrackId)
      : ProviderItemRef.of(provider, providerTrackId);

  @override
  List<Object?> get props => [
    provider,
    providerTrackId,
    title,
    artists,
    album,
    duration,
    artworkUrl,
  ];

  /// The value the player works with. Its id is the typed reference, never a
  /// row id: nothing is stored in the Track table and no file path exists.
  Track toTrack({DateTime? addedAt}) =>
      toTrackForKey(ref.storageKey, addedAt: addedAt);

  /// Reconstructs the player [Track] for an explicit virtual [refKey] (such as
  /// `direct:<provider>:<id>` when restored from snapshots).
  Track toTrackForKey(String refKey, {DateTime? addedAt}) => Track(
    id: refKey,
    title: title,
    artists: [
      for (final (i, name) in artists.indexed)
        Artist(id: '$refKey#$i', name: name),
    ],
    duration: duration ?? Duration.zero,
    source: Source(
      type: _sourceTypeOf(provider),
      originalUrl: '',
      isAvailable: true,
    ),
    addedAt: addedAt ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    album: album,
    imageUrl: artworkUrl,
  );

  static SourceType _sourceTypeOf(String provider) => switch (provider) {
    'youtube' => SourceType.youtube,
    'soundcloud' => SourceType.soundcloud,
    'spotify' => SourceType.spotify,
    _ => SourceType.unknown,
  };
}

extension SharedPlayableTrack on Track {
  /// True for a player item that is a provider song with a shared stream.
  bool get isSharedPlayable => isVirtualPlayableId(id);

  /// The provider identity to resolve the stream by, for a provider item.
  ProviderItemRef? get providerItemRef => isProviderItemId(id)
      ? ProviderItemRef.fromId(id.substring(ProviderItemRef.tag.length + 1))
      : null;

  DirectProviderItemRef? get directProviderItemRef => isDirectProviderItemId(id)
      ? DirectProviderItemRef.fromId(
          id.substring(DirectProviderItemRef.tag.length + 1),
        )
      : null;

  /// The shared asset to resolve the stream by, for a shared asset item.
  SharedAssetRef? get sharedAssetRef => isSharedAssetId(id)
      ? SharedAssetRef(id.substring(SharedAssetRef.tag.length + 1))
      : null;
}
