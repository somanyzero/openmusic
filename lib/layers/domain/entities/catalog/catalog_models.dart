import 'package:equatable/equatable.dart';

/// Global catalog entities, mirroring the backend `global_catalog` DTOs
/// (verified against backend aeb9e15). A [CatalogTrack] is a metadata-only
/// recording identity: it is not a cloud Track, has no audio object and is
/// never written to the local library.
enum CatalogSearchType {
  track,
  artist,
  album;

  String get wire => name;
}

/// What a provider can do, as declared by the backend. Informational in this
/// phase: the client does not act on `playback` yet.
class CatalogCapabilities extends Equatable {
  const CatalogCapabilities({
    required this.search,
    required this.metadata,
    required this.charts,
    required this.playback,
    required this.offline,
    required this.requiresUserAuth,
    required this.regionRestricted,
  });

  final bool search;
  final bool metadata;
  final bool charts;
  final bool playback;
  final bool offline;
  final bool requiresUserAuth;
  final bool regionRestricted;

  @override
  List<Object?> get props => [
    search,
    metadata,
    charts,
    playback,
    offline,
    requiresUserAuth,
    regionRestricted,
  ];
}

/// One provider's listing of a recording. The provider id is deliberately
/// separate from the catalog id: the same recording can have several sources.
class CatalogSource extends Equatable {
  const CatalogSource({
    required this.provider,
    required this.providerTrackId,
    required this.availability,
    required this.capabilities,
    this.url,
  });

  final String provider;
  final String providerTrackId;

  /// The provider's own web page, if any.
  final String? url;

  /// Backend values: `unknown` (not a guarantee) or `not_supported`.
  final String availability;
  final CatalogCapabilities capabilities;

  @override
  List<Object?> get props => [
    provider,
    providerTrackId,
    url,
    availability,
    capabilities,
  ];
}

class CatalogArtistRef extends Equatable {
  const CatalogArtistRef({required this.id, required this.name});

  final String id;
  final String name;

  @override
  List<Object?> get props => [id, name];
}

class CatalogAlbumRef extends Equatable {
  const CatalogAlbumRef({required this.id, required this.title});

  final String id;
  final String title;

  @override
  List<Object?> get props => [id, title];
}

/// `kind`: original, live, remix, remaster, acoustic, … or unknown.
class CatalogVersion extends Equatable {
  const CatalogVersion({required this.kind, this.label});

  final String kind;
  final String? label;

  /// Text worth showing next to the title; nothing for plain originals.
  String? get displayLabel {
    final text = label?.trim();
    if (text != null && text.isNotEmpty) return text;
    return kind == 'original' || kind == 'unknown' ? null : kind;
  }

  @override
  List<Object?> get props => [kind, label];
}

sealed class CatalogItem extends Equatable {
  const CatalogItem({required this.id});

  /// Catalog identity (not a provider id).
  final String id;

  String get displayTitle;
}

class CatalogTrack extends CatalogItem {
  const CatalogTrack({
    required super.id,
    required this.title,
    required this.version,
    this.artists = const [],
    this.album,
    this.durationMs,
    this.sources = const [],
    this.isrc,
    this.aliases = const [],
  });

  final String title;
  final List<CatalogArtistRef> artists;
  final CatalogAlbumRef? album;
  final int? durationMs;
  final CatalogVersion version;
  final List<CatalogSource> sources;

  /// Only present on the detail endpoint.
  final String? isrc;
  final List<String> aliases;

  @override
  String get displayTitle => title;

  String get artistLine => artists.map((a) => a.name).join(', ');

  Duration? get duration =>
      durationMs == null ? null : Duration(milliseconds: durationMs!);

  /// Catalog results cannot be played in this phase: no provider is wired to
  /// an authorized, resolvable audio source, whatever a source's
  /// `capabilities.playback` says. A later phase can derive this from
  /// [sources] without changing the identity model.
  bool get canPlay => false;

  @override
  List<Object?> get props => [
    id,
    title,
    artists,
    album,
    durationMs,
    version,
    sources,
    isrc,
    aliases,
  ];
}

class CatalogArtist extends CatalogItem {
  const CatalogArtist({
    required super.id,
    required this.name,
    this.disambiguation,
  });

  final String name;
  final String? disambiguation;

  @override
  String get displayTitle => name;

  @override
  List<Object?> get props => [id, name, disambiguation];
}

class CatalogAlbum extends CatalogItem {
  const CatalogAlbum({
    required super.id,
    required this.title,
    this.artistByline,
    this.albumType,
  });

  final String title;
  final String? artistByline;
  final String? albumType;

  @override
  String get displayTitle => title;

  @override
  List<Object?> get props => [id, title, artistByline, albumType];
}

/// Per-provider outcome of one search. Backend values: `ok`, `disabled`,
/// `skipped`, `rate_limited`, `timeout`, `unavailable`, `invalid_response`.
/// `skipped` (pages after the first) and `disabled` (no live access) are not
/// failures; only the other non-`ok` values mean results may be incomplete.
class CatalogProviderStatus extends Equatable {
  const CatalogProviderStatus({required this.provider, required this.status});

  final String provider;
  final String status;

  bool get isDegraded => const {
    'rate_limited',
    'timeout',
    'unavailable',
    'invalid_response',
  }.contains(status);

  @override
  List<Object?> get props => [provider, status];
}

class CatalogPage extends Equatable {
  const CatalogPage({
    this.items = const [],
    this.nextCursor,
    this.hasMore = false,
    this.providerStatus = const [],
  });

  final List<CatalogItem> items;
  final String? nextCursor;
  final bool hasMore;
  final List<CatalogProviderStatus> providerStatus;

  List<CatalogProviderStatus> get degradedProviders =>
      providerStatus.where((p) => p.isDegraded).toList(growable: false);

  @override
  List<Object?> get props => [items, nextCursor, hasMore, providerStatus];
}

/// `GET /v1/catalog/providers` entry.
class CatalogProviderInfo extends Equatable {
  const CatalogProviderInfo({
    required this.id,
    required this.displayName,
    required this.enabled,
    required this.live,
    required this.capabilities,
  });

  final String id;
  final String displayName;

  /// Allowed by configuration.
  final bool enabled;

  /// Outbound access is open (all backend gates passed).
  final bool live;
  final CatalogCapabilities capabilities;

  @override
  List<Object?> get props => [id, displayName, enabled, live, capabilities];
}
