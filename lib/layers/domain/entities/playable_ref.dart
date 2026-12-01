/// What a queue slot, a playlist entry or a history row points at. The kinds
/// are different identities and are never converted into one another:
///
/// * [TrackRef] - a row of the local Track table (a local file, an imported
///   track or an OwlSonic cloud track);
/// * [ExternalItemRef] - a Library item of a provider song without audio;
/// * [SharedAssetRef] - a verified OwlSonic shared audio asset;
/// * [CatalogRecordingRef] - a catalog recording (metadata only).
///
/// The id strings are opaque: nothing here parses a backend identifier.
sealed class PlayableRef {
  const PlayableRef(this.id);

  final String id;

  /// Stable storage tag of the kind.
  String get kind;

  /// A Track, a shared asset or a provider song with a stream can be handed
  /// to the audio engine; the other two need resolution first.
  bool get hasAudioByItself =>
      this is TrackRef ||
      this is SharedAssetRef ||
      this is ProviderItemRef ||
      this is DirectProviderItemRef;

  String get storageKey => '$kind:$id';

  /// Reads a [storageKey]; null for an unknown kind or an empty id (newer
  /// data is skipped, never guessed).
  static PlayableRef? parse(String storageKey) {
    final cut = storageKey.indexOf(':');
    if (cut <= 0 || cut == storageKey.length - 1) return null;
    final id = storageKey.substring(cut + 1);
    return switch (storageKey.substring(0, cut)) {
      TrackRef.tag => TrackRef(id),
      ProviderItemRef.tag => ProviderItemRef.fromId(id),
      DirectProviderItemRef.tag => DirectProviderItemRef.fromId(id),
      ExternalItemRef.tag => ExternalItemRef(id),
      SharedAssetRef.tag => SharedAssetRef(id),
      CatalogRecordingRef.tag => CatalogRecordingRef(id),
      _ => null,
    };
  }

  @override
  bool operator ==(Object other) =>
      other is PlayableRef && other.kind == kind && other.id == id;

  @override
  int get hashCode => Object.hash(kind, id);

  @override
  String toString() => storageKey;
}

final class TrackRef extends PlayableRef {
  const TrackRef(super.id);
  static const tag = 'track';
  @override
  String get kind => tag;
}

final class ExternalItemRef extends PlayableRef {
  const ExternalItemRef(super.id);
  static const tag = 'external';
  @override
  String get kind => tag;
}

final class SharedAssetRef extends PlayableRef {
  const SharedAssetRef(super.id);
  static const tag = 'shared';
  @override
  String get kind => tag;
  String get assetId => id;
}

final class CatalogRecordingRef extends PlayableRef {
  const CatalogRecordingRef(super.id);
  static const tag = 'catalog';
  @override
  String get kind => tag;
}

/// A provider song (`youtube` + a video id) queued to play from its verified
/// OwlSonic shared stream. It is the identity the stream is resolved and
/// renewed by; it is not a Track and has no file. [id] is
/// `<provider>:<provider track id>`.
final class ProviderItemRef extends PlayableRef {
  const ProviderItemRef(super.id);

  ProviderItemRef.of(String provider, String providerTrackId)
    : super('$provider:$providerTrackId');

  /// Null for an id that is not `<provider>:<id>` with both parts present.
  static ProviderItemRef? fromId(String id) {
    final cut = id.indexOf(':');
    if (cut <= 0 || cut == id.length - 1) return null;
    return ProviderItemRef(id);
  }

  static const tag = 'provider';
  @override
  String get kind => tag;

  String get provider => id.substring(0, id.indexOf(':'));
  String get providerTrackId => id.substring(id.indexOf(':') + 1);
}

/// An unsaved provider song read directly from its own audio endpoint.
/// Kept distinct from [ProviderItemRef], whose audio is resolved by OwlSonic.
final class DirectProviderItemRef extends PlayableRef {
  const DirectProviderItemRef(super.id);

  DirectProviderItemRef.of(String provider, String providerTrackId)
    : super('$provider:$providerTrackId');

  /// Null for an id that is not `<provider>:<id>` with both parts present.
  static DirectProviderItemRef? fromId(String id) {
    final cut = id.indexOf(':');
    if (cut <= 0 || cut == id.length - 1) return null;
    return DirectProviderItemRef(id);
  }

  static const tag = 'direct';
  @override
  String get kind => tag;

  String get provider => id.substring(0, id.indexOf(':'));
  String get providerTrackId => id.substring(id.indexOf(':') + 1);
}

bool isDirectProviderItemId(String id) =>
    id.startsWith('${DirectProviderItemRef.tag}:') &&
    DirectProviderItemRef.fromId(
          id.substring(DirectProviderItemRef.tag.length + 1),
        ) !=
        null;

/// Queue and session ids are plain strings. An id that names a provider item
/// is `provider:<provider>:<id>`; every other id is a Track id.
bool isProviderItemId(String id) =>
    id.startsWith('${ProviderItemRef.tag}:') &&
    ProviderItemRef.fromId(id.substring(ProviderItemRef.tag.length + 1)) !=
        null;

/// An id naming a shared audio asset (`shared:<asset id>`): Home and Wave items
/// that play without being saved.
bool isSharedAssetId(String id) =>
    id.startsWith('${SharedAssetRef.tag}:') &&
    id.length > SharedAssetRef.tag.length + 1;

/// A queue item that is not a row of the Track table (it has no file and no
/// library entry): a provider song or a shared asset, both played from a
/// verified OwlSonic stream.
bool isVirtualPlayableId(String id) =>
    isProviderItemId(id) || isSharedAssetId(id) || isDirectProviderItemId(id);
