import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/layers/data/repositories/cloud_aware_repositories.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/repositories/cloud_repositories.dart';
import 'package:owlsonic/layers/domain/repositories/owlsonic2_ports.dart';

/// Edits of a cloud playlist that holds saved songs next to Library tracks:
/// the order of ALL entries (the server wants every item) and removing one
/// entry. Duplicates are separate entries with their own ids. The answer of
/// the server is applied locally at once, then sync confirms it everywhere.
class MixedPlaylistService implements MixedPlaylistPort {
  MixedPlaylistService({
    required CloudPlaylistRepository remote,
    required OwlSonic2Api api,
    required CloudMutationContext cloud,
  }) : _remote = remote,
       _api = api,
       _cloud = cloud;

  final CloudPlaylistRepository _remote;
  final OwlSonic2Api _api;
  final CloudMutationContext _cloud;

  @override
  Stream<List<MixedPlaylistEntry>> watch(String playlistId) =>
      _cloud.store.watchMixedPlaylist(playlistId);

  /// [orderedItemIds] must list every current entry exactly once.
  @override
  Future<void> reorder(String playlistId, List<String> orderedItemIds) async {
    if (!_cloud.isEnabled()) throw const ValidationFailure('cloud.signedOut');
    final current = await _cloud.store.playlistEntries(playlistId);
    final ids = {for (final e in current) e.itemId};
    if (orderedItemIds.length != ids.length ||
        orderedItemIds.toSet().length != ids.length ||
        !ids.containsAll(orderedItemIds)) {
      throw ArgumentError.value(
        orderedItemIds,
        'orderedItemIds',
        'must list every entry of the playlist exactly once',
      );
    }
    await _cloud.store.applyPlaylistDetail(
      await _remote.reorder(playlistId, orderedItemIds),
    );
    await _cloud.store.setEntryPositions(playlistId, orderedItemIds);
    _cloud.requestSync();
  }

  @override
  Future<void> removeEntry(String playlistId, String itemId) async {
    if (!_cloud.isEnabled()) throw const ValidationFailure('cloud.signedOut');
    await _remote.removeItem(playlistId, itemId);
    await _cloud.store.applyPlaylistRefs(await _api.playlistRefs(playlistId));
    _cloud.requestSync();
  }
}
