import 'package:owlsonic/core/network/owlsonic/owlsonic_api_client.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/layers/domain/entities/catalog/catalog_models.dart';
import 'package:owlsonic/layers/domain/repositories/catalog_repository.dart';

/// `GET /v1/search`, `GET /v1/catalog/tracks/{id}` and
/// `GET /v1/catalog/providers` through the shared authenticated client.
/// Never talks to an external provider.
class OwlSonicCatalogRepository implements CatalogRepository {
  OwlSonicCatalogRepository({required OwlSonicApiClient client})
    : _client = client;

  final OwlSonicApiClient _client;

  @override
  Future<CatalogPage> search({
    required String query,
    CatalogSearchType type = CatalogSearchType.track,
    int limit = 20,
    String? cursor,
  }) async {
    final json = await _guard(
      () => _client.getJson(
        '/v1/search',
        query: {
          'q': query,
          'type': type.wire,
          'limit': limit,
          'cursor': cursor,
        },
      ),
    );
    return _decode(() => CatalogJson.page(json));
  }

  @override
  Future<CatalogTrack> track(String id) async {
    final json = await _guard(
      () => _client.getJson('/v1/catalog/tracks/${Uri.encodeComponent(id)}'),
    );
    return _decode(() => CatalogJson.trackDetail(json));
  }

  @override
  Future<List<CatalogProviderInfo>> providers() async {
    final json = await _guard(() => _client.getJson('/v1/catalog/providers'));
    return _decode(() => CatalogJson.providers(json));
  }

  T _decode<T>(T Function() parse) {
    try {
      return parse();
    } on FormatException catch (error) {
      throw CatalogException(CatalogFailureKind.server, error.message);
    }
  }

  Future<T> _guard<T>(Future<T> Function() call) async {
    try {
      return await call();
    } on OwlSonicApiException catch (error) {
      if (error.isUnauthorized) {
        throw const CatalogException(CatalogFailureKind.accountRequired);
      }
      if (error.isNetwork) {
        throw CatalogException(CatalogFailureKind.offline, error.code);
      }
      if (error.kind == OwlSonicApiErrorKind.notConfigured) {
        throw const CatalogException(CatalogFailureKind.unavailable);
      }
      switch ((error.statusCode, error.code)) {
        // Routes are mounted only when GLOBAL_CATALOG_ENABLED: a disabled
        // catalog answers the generic NOT_FOUND, an unknown id its own code.
        case (404, 'CATALOG_TRACK_NOT_FOUND'):
          throw const CatalogException(CatalogFailureKind.trackNotFound);
        case (404, _):
          throw const CatalogException(CatalogFailureKind.unavailable);
        case (400, 'INVALID_SEARCH_CURSOR'):
          throw const CatalogException(CatalogFailureKind.invalidCursor);
        case (429, _):
          throw const CatalogException(CatalogFailureKind.rateLimited);
      }
      throw CatalogException(CatalogFailureKind.server, error.code);
    }
  }
}

/// Strict decoder for the catalog wire format (backend `schemas.py`).
/// Required keys must be present with the right type, nullable ones may be
/// `null` but not absent; extra keys are ignored. A violation throws
/// [FormatException], which the repository reports as a server failure.
abstract final class CatalogJson {
  static CatalogPage page(Map<String, dynamic> json) {
    final rawItems = _list(json, 'items');
    final items = <CatalogItem>[];
    for (final raw in rawItems) {
      final map = _asMap(raw, 'item');
      final type = _string(map, 'type');
      // Search is a discriminated union; a type this client does not know
      // is skipped rather than failing the page.
      if (type == 'track') {
        items.add(_track(map));
      } else if (type == 'artist') {
        items.add(
          CatalogArtist(
            id: _string(map, 'id'),
            name: _string(map, 'name'),
            disambiguation: _optString(map, 'disambiguation'),
          ),
        );
      } else if (type == 'album') {
        items.add(
          CatalogAlbum(
            id: _string(map, 'id'),
            title: _string(map, 'title'),
            artistByline: _optString(map, 'artist_byline'),
            albumType: _optString(map, 'album_type'),
          ),
        );
      }
    }
    final cursor = _nullableString(json, 'next_cursor');
    final hasMore = _bool(json, 'has_more');
    if (hasMore && cursor == null) {
      throw const FormatException('has_more without next_cursor');
    }
    return CatalogPage(
      items: items,
      nextCursor: cursor,
      hasMore: hasMore,
      providerStatus: [
        for (final entry in _list(json, 'provider_status'))
          _providerStatus(_asMap(entry, 'provider_status')),
      ],
    );
  }

  /// The detail endpoint returns a `CatalogTrackDetail`: the summary fields
  /// without `type`, plus `isrc`, `aliases` and timestamps.
  static CatalogTrack trackDetail(Map<String, dynamic> json) => _track(
    json,
    isrc: _nullableString(json, 'isrc'),
    aliases: [for (final a in _list(json, 'aliases')) _scalarString(a)],
  );

  static List<CatalogProviderInfo> providers(Map<String, dynamic> json) => [
    for (final raw in _list(json, 'items'))
      _providerInfo(_asMap(raw, 'provider')),
  ];

  static CatalogProviderStatus _providerStatus(Map<String, dynamic> json) =>
      CatalogProviderStatus(
        provider: _string(json, 'provider'),
        status: _string(json, 'status'),
      );

  static CatalogProviderInfo _providerInfo(Map<String, dynamic> json) =>
      CatalogProviderInfo(
        id: _string(json, 'id'),
        displayName: _string(json, 'display_name'),
        enabled: _bool(json, 'enabled'),
        live: _bool(json, 'live'),
        capabilities: _capabilities(_map(json, 'capabilities')),
      );

  static CatalogTrack _track(
    Map<String, dynamic> json, {
    String? isrc,
    List<String> aliases = const [],
  }) {
    final duration = _nullable(json, 'duration_ms');
    if (duration != null && duration is! int) {
      throw const FormatException('duration_ms must be an integer or null');
    }
    final album = _nullable(json, 'album');
    final version = _map(json, 'version');
    return CatalogTrack(
      id: _string(json, 'id'),
      title: _string(json, 'title'),
      artists: [
        for (final a in _list(json, 'artists'))
          CatalogArtistRef(
            id: _string(_asMap(a, 'artist'), 'id'),
            name: _string(_asMap(a, 'artist'), 'name'),
          ),
      ],
      album: album == null
          ? null
          : CatalogAlbumRef(
              id: _string(_asMap(album, 'album'), 'id'),
              title: _string(_asMap(album, 'album'), 'title'),
            ),
      durationMs: duration as int?,
      version: CatalogVersion(
        kind: _string(version, 'kind'),
        label: _nullableString(version, 'label'),
      ),
      sources: [
        for (final s in _list(json, 'sources')) _source(_asMap(s, 'source')),
      ],
      isrc: isrc,
      aliases: aliases,
    );
  }

  static CatalogSource _source(Map<String, dynamic> json) => CatalogSource(
    provider: _string(json, 'provider'),
    providerTrackId: _string(json, 'provider_track_id'),
    url: _nullableString(json, 'url'),
    availability: _string(json, 'availability'),
    capabilities: _capabilities(_map(json, 'capabilities')),
  );

  static CatalogCapabilities _capabilities(Map<String, dynamic> json) =>
      CatalogCapabilities(
        search: _bool(json, 'search'),
        metadata: _bool(json, 'metadata'),
        charts: _bool(json, 'charts'),
        playback: _bool(json, 'playback'),
        offline: _bool(json, 'offline'),
        requiresUserAuth: _bool(json, 'requires_user_auth'),
        regionRestricted: _bool(json, 'region_restricted'),
      );

  // ---- strict accessors -------------------------------------------------

  static Object? _nullable(Map<String, dynamic> json, String key) {
    if (!json.containsKey(key)) throw FormatException('$key missing');
    return json[key];
  }

  static String _string(Map<String, dynamic> json, String key) {
    final value = json[key];
    if (value is! String) throw FormatException('$key must be a string');
    return value;
  }

  static String? _nullableString(Map<String, dynamic> json, String key) {
    final value = _nullable(json, key);
    if (value != null && value is! String) {
      throw FormatException('$key must be a string or null');
    }
    return value as String?;
  }

  /// Optional key (may be absent or null).
  static String? _optString(Map<String, dynamic> json, String key) {
    final value = json[key];
    if (value != null && value is! String) {
      throw FormatException('$key must be a string or null');
    }
    return value as String?;
  }

  static String _scalarString(Object? value) {
    if (value is! String) throw const FormatException('expected a string');
    return value;
  }

  static bool _bool(Map<String, dynamic> json, String key) {
    final value = json[key];
    if (value is! bool) throw FormatException('$key must be a boolean');
    return value;
  }

  static List<Object?> _list(Map<String, dynamic> json, String key) {
    final value = json[key];
    if (value is! List) throw FormatException('$key must be a list');
    return value;
  }

  static Map<String, dynamic> _map(Map<String, dynamic> json, String key) =>
      _asMap(json[key], key);

  static Map<String, dynamic> _asMap(Object? value, String what) {
    if (value is! Map) throw FormatException('$what must be an object');
    return Map<String, dynamic>.from(value);
  }
}
