import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/core/network/owlsonic/client_capabilities.dart';
import 'package:owlsonic/layers/data/repositories/cloud_local_store.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/layers/domain/repositories/owlsonic2_ports.dart';
import 'package:uuid/uuid.dart';

/// Songs saved to the account's Library WITHOUT OwlSonic audio.
///
/// "Save" here means exactly that: a Library entry. It does not download,
/// upload, play or add to a playlist; those are separate actions. The UI reads
/// the local database; each mutation goes to the server first and its answer
/// is applied locally at once, then sync confirms it on every device.
class ExternalLibraryRepository implements ExternalLibraryPort {
  ExternalLibraryRepository({
    required OwlSonic2Api api,
    required CloudLocalStore store,
    required bool Function() isEnabled,
    required void Function() requestSync,
    ClientCapabilities Function()? capabilities,
    String Function()? newEntryId,
  }) : _api = api,
       _store = store,
       _isEnabled = isEnabled,
       _requestSync = requestSync,
       _capabilities = capabilities ?? (() => const ClientCapabilities()),
       _newEntryId = newEntryId ?? (() => const Uuid().v7());

  final OwlSonic2Api _api;
  final CloudLocalStore _store;
  final bool Function() _isEnabled;
  final void Function() _requestSync;
  final ClientCapabilities Function() _capabilities;
  final String Function() _newEntryId;

  /// False while the server has not enabled the unified Library: nothing is
  /// offered and nothing is sent.
  @override
  bool get isAvailable => _isEnabled();

  @override
  Stream<List<ExternalItem>> watch() => _store.watchExternalItems().map(
    (rows) => [
      for (final r in rows)
        ExternalItem(
          id: r.itemId,
          provider: r.provider,
          providerTrackId: r.providerTrackId,
          title: r.title,
          artistName: r.artistName,
          albumTitle: r.albumTitle,
          durationMs: r.durationMs,
          artworkUrl: r.artworkUrl,
          favorite: r.favorite,
          addedAt: r.addedAt,
          updatedAt: r.updatedAt,
        ),
    ],
  );

  /// Save a provider song. Idempotent by (provider, provider song): saving it
  /// again returns the same item and keeps its favorite flag.
  @override
  Future<ExternalItem> save({
    required String provider,
    required String providerTrackId,
    required String title,
    String? artistName,
    String? albumTitle,
    int? durationMs,
    String? artworkUrl,
  }) async {
    _require();
    final item = await _api.upsertExternal(
      provider: provider,
      providerTrackId: providerTrackId,
      title: title,
      artistName: artistName,
      albumTitle: albumTitle,
      durationMs: durationMs,
      // Only https artwork is accepted by the contract; anything else is left
      // out rather than rejected.
      artworkUrl: artworkUrl != null && artworkUrl.startsWith('https://')
          ? artworkUrl
          : null,
    );
    await _store.applyExternalItem(item);
    _requestSync();
    return item;
  }

  /// Saves a shared asset (a Home / Wave item) by its id. The server derives
  /// the identity and display fields; an item that is already saved keeps its
  /// favorite flag and the answer is applied locally like any external item.
  @override
  Future<ExternalItem> saveSharedAsset(String assetId) async {
    _require();
    final item = await _api.saveSharedAsset(assetId);
    await _store.applyExternalItem(item);
    _requestSync();
    return item;
  }

  /// Like adds to the Library and marks it favorite; unlike clears only the
  /// favorite flag (the item stays saved).
  @override
  Future<ExternalItem> like({
    required String provider,
    required String providerTrackId,
    required String title,
    String? artistName,
    String? albumTitle,
    int? durationMs,
    String? artworkUrl,
  }) async {
    final saved = await save(
      provider: provider,
      providerTrackId: providerTrackId,
      title: title,
      artistName: artistName,
      albumTitle: albumTitle,
      durationMs: durationMs,
      artworkUrl: artworkUrl,
    );
    return saved.favorite ? saved : setFavorite(saved.id, true);
  }

  @override
  Future<ExternalItem> unlike(String itemId) => setFavorite(itemId, false);

  @override
  Future<ExternalItem> setFavorite(String itemId, bool favorite) async {
    _require();
    final item = await _api.setExternalFavorite(itemId, favorite);
    await _store.applyExternalItem(item);
    _requestSync();
    return item;
  }

  /// Removes it from the Library (a tombstone on the server). Playlist entries
  /// that pointed at it stay and show as unavailable.
  @override
  Future<void> remove(String itemId) async {
    _require();
    await _api.deleteExternal(itemId);
    await _store.removeExternalItem(itemId);
    _requestSync();
  }

  /// Adds an item to a cloud playlist; duplicates are allowed. The answer of
  /// the typed list endpoint replaces the local list, so order is the server's.
  @override
  Future<void> addToPlaylist(String playlistId, String externalItemId) async {
    _require();
    await _api.addExternalToPlaylist(
      playlistId,
      entryId: _newEntryId(),
      externalItemId: externalItemId,
      capabilities: _capabilities(),
    );
    await _store.applyPlaylistRefs(await _api.playlistRefs(playlistId));
    _requestSync();
  }

  void _require() {
    if (!_isEnabled()) {
      throw const ValidationFailure('cloud.unifiedLibraryOff');
    }
  }
}
