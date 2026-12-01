import 'package:owlsonic/layers/domain/entities/catalog/catalog_models.dart';

enum CatalogFailureKind {
  /// No valid OwlSonic session; catalog routes need an account.
  accountRequired,

  /// The routes answered a generic 404: the global catalog is switched off.
  unavailable,

  /// `CATALOG_TRACK_NOT_FOUND`: the catalog is on, this track id is unknown.
  trackNotFound,

  /// `INVALID_SEARCH_CURSOR`: restart the search without a cursor.
  invalidCursor,

  /// HTTP 429; retry later.
  rateLimited,

  /// No usable connection or the request timed out.
  offline,

  /// Any other backend failure, including an undecodable response.
  server,
}

class CatalogException implements Exception {
  const CatalogException(this.kind, [this.message = '']);

  final CatalogFailureKind kind;
  final String message;

  @override
  String toString() =>
      'CatalogException($kind${message.isEmpty ? '' : ': $message'})';
}

abstract interface class CatalogRepository {
  /// Throws [CatalogException].
  Future<CatalogPage> search({
    required String query,
    CatalogSearchType type = CatalogSearchType.track,
    int limit = 20,
    String? cursor,
  });

  /// Throws [CatalogException].
  Future<CatalogTrack> track(String id);

  /// Throws [CatalogException].
  Future<List<CatalogProviderInfo>> providers();
}
