import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:owlsonic/layers/domain/entities/catalog/catalog_models.dart';
import 'package:owlsonic/layers/domain/repositories/catalog_repository.dart';

/// JSON under `test/fixtures/catalog/` follows the backend schemas
/// (`app/modules/global_catalog/schemas.py` at aeb9e15) and the key sets
/// asserted by its `test_the_search_response_shape_is_unambiguous`.
Map<String, dynamic> catalogFixture(String name) =>
    jsonDecode(File('test/fixtures/catalog/$name.json').readAsStringSync())
        as Map<String, dynamic>;

const _caps = CatalogCapabilities(
  search: true,
  metadata: true,
  charts: false,
  playback: false,
  offline: false,
  requiresUserAuth: false,
  regionRestricted: false,
);

CatalogTrack catalogTrack(String id, {String title = 'Teardrop'}) =>
    CatalogTrack(
      id: id,
      title: title,
      version: const CatalogVersion(kind: 'original'),
      artists: const [CatalogArtistRef(id: 'ar-1', name: 'Massive Attack')],
      album: const CatalogAlbumRef(id: 'al-1', title: 'Mezzanine'),
      sources: const [
        CatalogSource(
          provider: 'musicbrainz',
          providerTrackId: 'mb-9',
          availability: 'not_supported',
          capabilities: _caps,
        ),
      ],
    );

class SearchCall {
  SearchCall(this.query, this.type, this.cursor);
  final String query;
  final CatalogSearchType type;
  final String? cursor;
  final completer = Completer<CatalogPage>();
}

/// Repository whose searches complete only when the test says so.
class FakeCatalogRepository implements CatalogRepository {
  final calls = <SearchCall>[];
  final trackCalls = <String>[];
  CatalogTrack? trackResult;
  CatalogException? trackError;

  @override
  Future<CatalogPage> search({
    required String query,
    CatalogSearchType type = CatalogSearchType.track,
    int limit = 20,
    String? cursor,
  }) {
    final call = SearchCall(query, type, cursor);
    calls.add(call);
    return call.completer.future;
  }

  @override
  Future<CatalogTrack> track(String id) async {
    trackCalls.add(id);
    if (trackError != null) throw trackError!;
    return trackResult ?? catalogTrack(id);
  }

  @override
  Future<List<CatalogProviderInfo>> providers() async => const [];
}
