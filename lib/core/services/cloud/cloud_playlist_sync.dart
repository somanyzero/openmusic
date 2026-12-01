import 'package:owlsonic/core/network/owlsonic/auth_session.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/data/repositories/cloud_aware_repositories.dart'
    show isUuidV7;
import 'package:owlsonic/layers/data/repositories/cloud_local_store.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_models.dart';
import 'package:owlsonic/layers/domain/repositories/cloud_repositories.dart';
import 'package:uuid/uuid.dart';

/// Sends playlists to OwlSonic and keeps them complete.
///
/// - A playlist that exists only on this device becomes a cloud playlist (same
///   id) holding the songs that are already in the cloud library.
/// - Songs that are not in the cloud library stay in the playlist on this
///   device, marked "not synced", and are added to the server playlist as soon
///   as they are uploaded.
///
/// Safe to run repeatedly: every step only adds what the server is missing,
/// so an interrupted pass is finished by the next one.
class CloudPlaylistSync {
  CloudPlaylistSync({
    required CloudLocalStore store,
    required CloudPlaylistRepository remote,
    AuthSession? session,
    AccountScope? scope,
    String Function()? newItemId,
  }) : _store = store,
       _remote = remote,
       _session = session,
       _scope = scope,
       _newItemId = newItemId ?? (() => const Uuid().v7());

  final CloudLocalStore _store;
  final CloudPlaylistRepository _remote;
  final AuthSession? _session;
  final AccountScope? _scope;
  final String Function() _newItemId;

  Future<bool> hasLocalOnlyPlaylists() async =>
      (await _store.localOnlyPlaylists()).isNotEmpty;

  bool Function() _guardCurrent() {
    final session = _session;
    final epoch = session?.epoch;
    final scope = _scope;
    final work = scope?.begin();
    return () {
      if (session != null &&
          (!session.isSignedIn || !session.isCurrent(epoch!))) {
        return false;
      }
      if (scope != null && (work == null || !work.isCurrent)) {
        return false;
      }
      return true;
    };
  }

  Future<void> reconcile() async {
    final current = _guardCurrent();
    if (!current()) return;
    await _promoteLocalPlaylists(current: current);
    if (!current()) return;
    await addUploadedTracks(current: current);
  }

  Future<void> _promoteLocalPlaylists({bool Function()? current}) async {
    final isCurrent = current ?? _guardCurrent();
    if (!isCurrent()) return;
    final playlists = await _store.localOnlyPlaylists();
    for (final playlist in playlists) {
      if (!isCurrent()) return;
      var playlistId = playlist.id;
      if (!isUuidV7(playlistId)) {
        final nextId = _newItemId();
        await _store.rekeyLocalPlaylist(playlistId, nextId);
        playlistId = nextId;
        if (!isCurrent()) return;
      }
      try {
        final cloudTracks = await _store.cloudTrackIdsAmong(playlist.trackIds);
        if (!isCurrent()) return;
        final detail = await _existingOrCreate(playlistId, playlist.name);
        if (!isCurrent()) return;
        final remainingOnServer = <String, int>{};
        for (final item in detail.items) {
          remainingOnServer.update(
            item.trackId,
            (count) => count + 1,
            ifAbsent: () => 1,
          );
        }
        for (final trackId in playlist.trackIds) {
          if (!isCurrent()) return;
          if (!cloudTracks.contains(trackId)) continue;
          final existingCount = remainingOnServer[trackId] ?? 0;
          if (existingCount > 0) {
            if (existingCount == 1) {
              remainingOnServer.remove(trackId);
            } else {
              remainingOnServer[trackId] = existingCount - 1;
            }
            continue;
          }
          await _remote.addItem(
            playlistId,
            itemId: _newItemId(),
            trackId: trackId,
          );
        }
        if (!isCurrent()) return;
        final refreshed = await _remote.get(playlistId);
        if (!isCurrent()) return;
        await _store.applyPlaylistDetail(refreshed);
      } on OwlSonicApiException catch (error) {
        if (error.isNetwork || error.isUnauthorized || error.isCancelled) {
          rethrow;
        }
        await _log('promote $playlistId', error);
      }
    }
  }

  /// Adds songs that reached the cloud library since they were put into a
  /// cloud playlist.
  Future<void> addUploadedTracks({bool Function()? current}) async {
    final isCurrent = current ?? _guardCurrent();
    if (!isCurrent()) return;
    final waiting = await _store.cloudPlaylistsAwaitingTracks();
    for (final entry in waiting.entries) {
      if (!isCurrent()) return;
      try {
        for (final trackId in entry.value) {
          if (!isCurrent()) return;
          await _remote.addItem(
            entry.key,
            itemId: _newItemId(),
            trackId: trackId,
          );
        }
        if (!isCurrent()) return;
        final refreshed = await _remote.get(entry.key);
        if (!isCurrent()) return;
        await _store.applyPlaylistDetail(refreshed);
      } on OwlSonicApiException catch (error) {
        if (error.isNetwork || error.isUnauthorized || error.isCancelled) {
          rethrow;
        }
        await _log('add songs to ${entry.key}', error);
      }
    }
  }

  /// A retry after an interrupted promotion finds the playlist already there.
  Future<CloudPlaylist> _existingOrCreate(String id, String name) async {
    try {
      return await _remote.get(id);
    } on OwlSonicApiException catch (error) {
      if (error.statusCode != 404) rethrow;
      return _remote.create(id: id, name: name);
    }
  }

  Future<void> _log(String what, Object error) => AppLogger.warning(
    'Playlist sync: could not $what.',
    operation: 'owlsonic.playlist_sync',
    error: error,
  );
}
