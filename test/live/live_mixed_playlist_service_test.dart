import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/network/owlsonic/client_capabilities.dart';
import 'package:owlsonic/layers/data/repositories/cloud_aware_repositories.dart';
import 'package:owlsonic/layers/data/repositories/mixed_playlist_service.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic_cloud_repositories.dart';
import 'package:uuid/uuid.dart';

import 'live_env.dart';

/// The mixed-playlist edits behind the playlist screen (MixedPlaylistService)
/// over real HTTP: order of ALL entries, duplicates, removing one entry, and a
/// second device of the same account seeing the same order.
/// VERIFIED_REAL_HTTP (no UI involved).
void main() {
  final env = LiveEnv.tryLoad();
  final skip = env == null ? LiveEnv.skipReason : null;
  const uuid = Uuid();
  const caps = ClientCapabilities({'sync-ext.v1'});

  test(
    'reorder every entry, remove one duplicate, and another device follows',
    () async {
      final dir = await Directory.systemTemp.createTemp('owl_live_mixed_');
      addTearDown(() => dir.delete(recursive: true));
      final one = await LiveDevice.newAccount(env!, 'mix-a1', capable: true);
      addTearDown(one.close);
      final two = await LiveDevice.signIn(
        env,
        email: one.live.email!,
        installation: 'mix-a2-${DateTime.now().microsecondsSinceEpoch}',
        capable: true,
      );
      addTearDown(two.close);

      final trackId = await uploadPrivateTrack(
        one.live,
        dir,
        'Mixed Own Song',
        frequency: 900 + DateTime.now().millisecond % 90,
      );
      final saved = await one.api.upsertExternal(
        provider: 'soundcloud',
        providerTrackId: 'mix-${DateTime.now().microsecondsSinceEpoch}',
        title: 'Mixed Saved',
      );
      final remote = OwlSonicPlaylistRepository(
        one.client,
        capabilities: () => caps,
      );
      final playlistId = uuid.v7();
      await remote.create(id: playlistId, name: 'Mixed UI service');
      await remote.addItem(playlistId, itemId: uuid.v7(), trackId: trackId);
      for (var i = 0; i < 2; i++) {
        await one.api.addExternalToPlaylist(
          playlistId,
          entryId: uuid.v7(),
          externalItemId: saved.id,
          capabilities: caps,
        );
      }
      await one.sync();

      final service = MixedPlaylistService(
        remote: remote,
        api: one.api,
        cloud: CloudMutationContext(
          store: one.store,
          isEnabled: () => true,
          requestSync: () {},
        ),
      );
      var entries = await one.store.playlistEntries(playlistId);
      expect(entries.map((e) => e.isExternal), [false, true, true]);

      // Reverse the whole mixed list.
      final reversed = entries.reversed.map((e) => e.itemId).toList();
      await service.reorder(playlistId, reversed);
      entries = await one.store.playlistEntries(playlistId);
      expect(entries.map((e) => e.itemId), reversed);
      expect(
        (await one.api.playlistRefs(playlistId)).items.map((e) => e.id),
        reversed,
        reason: 'the server holds the same typed order',
      );

      // A partial list is refused before anything is sent.
      await expectLater(
        service.reorder(playlistId, reversed.take(2).toList()),
        throwsA(isA<ArgumentError>()),
      );

      // Removing ONE of the duplicate entries keeps the other.
      final firstExternal = entries.firstWhere((e) => e.isExternal);
      await service.removeEntry(playlistId, firstExternal.itemId);
      entries = await one.store.playlistEntries(playlistId);
      expect(entries, hasLength(2));
      expect(entries.where((e) => e.isExternal), hasLength(1));

      await two.sync();
      expect(
        (await two.store.playlistEntries(playlistId)).map((e) => e.itemId),
        entries.map((e) => e.itemId),
      );
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
