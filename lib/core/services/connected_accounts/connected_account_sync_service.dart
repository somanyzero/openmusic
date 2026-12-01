import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/cloud/account_track_service.dart';
import 'package:owlsonic/core/services/cloud/cloud_playlist_sync.dart';
import 'package:owlsonic/core/services/playback/catalog_query_stream_resolver.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/core/utils/secure_storage_options.dart';
import 'package:owlsonic/layers/data/datasources/local/connected_accounts/connected_accounts_drift_store.dart';
import 'package:owlsonic/layers/data/datasources/local/track/track_local_data_source.dart';
import 'package:owlsonic/layers/data/models/track_dto.dart';
import 'package:owlsonic/layers/data/repositories/cloud_local_store.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_models.dart';
import 'package:owlsonic/layers/domain/entities/connected_accounts/connected_account_models.dart';
import 'package:owlsonic/layers/domain/entities/playlist.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_like_level.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/repositories/cloud_repositories.dart';
import 'package:owlsonic/layers/domain/repositories/playlist_repository.dart';
import 'package:owlsonic/layers/domain/repositories/search_source.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

abstract interface class ConnectedCredentialVault {
  Future<StoredServiceCredentials?> read(
    String ownerKey,
    ConnectedMusicProvider provider,
  );
  Future<void> write(
    String ownerKey,
    StoredServiceCredentials credentials,
  );
  Future<void> delete(String ownerKey, ConnectedMusicProvider provider);
}

class SecureStorageCredentialVault implements ConnectedCredentialVault {
  const SecureStorageCredentialVault([FlutterSecureStorage? storage])
    : _storage =
          storage ??
          const FlutterSecureStorage(
            iOptions: IOSOptions(
              accessibility: KeychainAccessibility.first_unlock_this_device,
            ),
            mOptions: macOsKeychainOptions,
          );
  final FlutterSecureStorage _storage;

  String _key(String ownerKey, ConnectedMusicProvider p) =>
      'owlsonic.connected.v1.$ownerKey.${p.apiKey}';

  @override
  Future<StoredServiceCredentials?> read(
    String ownerKey,
    ConnectedMusicProvider provider,
  ) async {
    final raw = await _storage.read(key: _key(ownerKey, provider));
    if (raw == null || raw.isEmpty) return null;
    try {
      final map = jsonDecode(raw);
      if (map is Map<String, dynamic>) {
        return StoredServiceCredentials.fromJson(map);
      }
      if (map is Map) {
        return StoredServiceCredentials.fromJson(
          Map<String, dynamic>.from(map),
        );
      }
    } catch (_) {}
    return null;
  }

  @override
  Future<void> write(
    String ownerKey,
    StoredServiceCredentials credentials,
  ) => _storage.write(
    key: _key(ownerKey, credentials.provider),
    value: jsonEncode(credentials.toJson()),
  );

  @override
  Future<void> delete(String ownerKey, ConnectedMusicProvider provider) =>
      _storage.delete(key: _key(ownerKey, provider));
}

class ConnectedSyncOutcome {
  const ConnectedSyncOutcome({
    required this.addedTracks,
    required this.claimedZeroUpload,
    required this.queuedForHydration,
    required this.playlistsUpdated,
  });

  final int addedTracks;
  final int claimedZeroUpload;
  final int queuedForHydration;
  final int playlistsUpdated;
}

class ConnectedAccountSyncService {
  ConnectedAccountSyncService({
    required AccountScope accountScope,
    required SharedPreferences prefs,
    required ConnectedCredentialVault vault,
    required ConnectedAccountsDriftStore driftStore,
    required Map<ConnectedMusicProvider, ExternalMusicAccountConnector>
    connectors,
    required TrackRepository trackRepository,
    required TrackLocalDataSource trackLocalSource,
    required PlaylistRepository playlistRepository,
    required SearchSource searchSource,
    required AccountTrackService accountTrackService,
    required CloudLocalStore cloudLocalStore,
    CloudProviderClaimRepository? batchClaimer,
    CloudPlaylistSync? playlistSync,
    void Function()? onLibraryMutated,
    Duration autoSyncInterval = const Duration(minutes: 30),
    Duration youtubeHydrationSpacing = const Duration(milliseconds: 1800),
    Uuid uuid = const Uuid(),
  }) : _scope = accountScope,
       _prefs = prefs,
       _vault = vault,
       _store = driftStore,
       _connectors = connectors,
       _tracks = trackRepository,
       _trackLocal = trackLocalSource,
       _playlists = playlistRepository,
       _search = searchSource,
       _accountTrackService = accountTrackService,
       _cloudLocal = cloudLocalStore,
       _batchClaimer = batchClaimer,
       _playlistSync = playlistSync,
       _onLibraryMutated = onLibraryMutated,
       _autoSyncInterval = autoSyncInterval,
       _youtubeHydrationSpacing = youtubeHydrationSpacing,
       _uuid = uuid {
    _scope.addListener(_onScopeChanged);
  }

  final AccountScope _scope;
  final SharedPreferences _prefs;
  final ConnectedCredentialVault _vault;
  final ConnectedAccountsDriftStore _store;
  final Map<ConnectedMusicProvider, ExternalMusicAccountConnector> _connectors;
  final TrackRepository _tracks;
  final TrackLocalDataSource _trackLocal;
  final PlaylistRepository _playlists;
  final SearchSource _search;
  final AccountTrackService _accountTrackService;
  final CloudLocalStore _cloudLocal;
  final CloudProviderClaimRepository? _batchClaimer;
  final CloudPlaylistSync? _playlistSync;
  final void Function()? _onLibraryMutated;
  final Duration _autoSyncInterval;
  final Duration _youtubeHydrationSpacing;
  final Uuid _uuid;

  final ValueNotifier<Map<ConnectedMusicProvider, ConnectedServiceViewState>>
  _states = ValueNotifier({
    for (final p in ConnectedMusicProvider.values)
      p: ConnectedServiceViewState(provider: p),
  });

  ValueListenable<Map<ConnectedMusicProvider, ConnectedServiceViewState>>
  get states => _states;

  bool _disposed = false;
  bool _hydrationPaused = false;
  bool _workerRunning = false;
  String? _activeHydratingTitle;
  ConnectedMusicProvider? _activeHydratingProvider;
  double _avgSecondsPerTrack = 6.5;
  int _completedSamples = 0;
  Timer? _autoSyncTimer;
  final Set<ConnectedMusicProvider> _syncInFlight = {};

  Duration? _estimateRemaining(int queuedCount) {
    if (_hydrationPaused || queuedCount <= 0) return null;
    final secs = (queuedCount * _avgSecondsPerTrack).round();
    return Duration(seconds: secs < 1 ? 1 : secs);
  }

  String get _ownerKey => _scope.ownerKey ?? 'local';

  String _profilePrefKey(String owner, ConnectedMusicProvider p) =>
      'owlsonic.connected.profile.$owner.${p.apiKey}';
  String _scopePrefKey(String owner, ConnectedMusicProvider p) =>
      'owlsonic.connected.scope.$owner.${p.apiKey}';
  String _lastSyncPrefKey(String owner, ConnectedMusicProvider p) =>
      'owlsonic.connected.lastSync.$owner.${p.apiKey}';
  String _pausedPrefKey(String owner) => 'owlsonic.connected.paused.$owner';

  Future<void> initialize() async {
    await _reloadStateForCurrentOwner();
    _schedulePeriodicAutoSync();
    // Kick off gentle startup delta sync after 4 seconds for connected accounts
    // with autoSyncEnabled = true, plus resume any pending R2 hydration jobs.
    Future<void>.delayed(const Duration(seconds: 4), () {
      if (_disposed) return;
      unawaited(runAutoSyncPass());
      _kickHydrationWorker();
    });
  }

  void _onScopeChanged(String? previous, String? next) {
    if (_disposed) return;
    unawaited(_reloadStateForCurrentOwner());
  }

  void _schedulePeriodicAutoSync() {
    _autoSyncTimer?.cancel();
    _autoSyncTimer = Timer.periodic(_autoSyncInterval, (_) {
      if (!_disposed) unawaited(runAutoSyncPass());
    });
  }

  Future<void> _reloadStateForCurrentOwner() async {
    if (_disposed) return;
    final owner = _ownerKey;
    _hydrationPaused = _prefs.getBool(_pausedPrefKey(owner)) ?? false;
    final Map<String, ({int completed, int failed, int queued})> counts;
    try {
      counts = await _store.countsByProvider(ownerKey: owner);
    } catch (_) {
      return;
    }
    if (_disposed) return;
    final next = <ConnectedMusicProvider, ConnectedServiceViewState>{};

    for (final p in ConnectedMusicProvider.values) {
      ConnectedAccountProfile? profile;
      final rawProfile = _prefs.getString(_profilePrefKey(owner, p));
      if (rawProfile != null && rawProfile.isNotEmpty) {
        try {
          final decoded = jsonDecode(rawProfile);
          if (decoded is Map<String, dynamic>) {
            profile = ConnectedAccountProfile.fromJson(decoded);
          } else if (decoded is Map) {
            profile = ConnectedAccountProfile.fromJson(
              Map<String, dynamic>.from(decoded),
            );
          }
        } catch (_) {}
      }
      final scope = ConnectedSyncScope.decode(
        _prefs.getString(_scopePrefKey(owner, p)),
      );
      final lastSyncMs = _prefs.getInt(_lastSyncPrefKey(owner, p));
      final provCounts = counts[p.apiKey];
      next[p] = ConnectedServiceViewState(
        provider: p,
        profile: profile,
        scope: scope,
        syncing: _syncInFlight.contains(p),
        lastSyncedAt: lastSyncMs != null
            ? DateTime.fromMillisecondsSinceEpoch(lastSyncMs)
            : null,
        hydration: HydrationProgress(
          queuedCount: provCounts?.queued ?? 0,
          completedCount: provCounts?.completed ?? 0,
          failedCount: provCounts?.failed ?? 0,
          paused: _hydrationPaused,
          activeTitle: _activeHydratingProvider == p
              ? _activeHydratingTitle
              : null,
          estimatedRemaining: _estimateRemaining(provCounts?.queued ?? 0),
        ),
      );
    }
    if (!_disposed) {
      _states.value = Map.unmodifiable(next);
      _kickHydrationWorker();
    }
  }

  void _mutateProvider(
    ConnectedMusicProvider provider,
    ConnectedServiceViewState Function(ConnectedServiceViewState current) fn,
  ) {
    if (_disposed) return;
    final next = Map<ConnectedMusicProvider, ConnectedServiceViewState>.from(
      _states.value,
    );
    final current =
        next[provider] ?? ConnectedServiceViewState(provider: provider);
    next[provider] = fn(current);
    _states.value = Map.unmodifiable(next);
  }

  Future<void> _refreshHydrationCounts() async {
    if (_disposed) return;
    final counts = await _store.countsByProvider(ownerKey: _ownerKey);
    if (_disposed) return;
    final next = Map<ConnectedMusicProvider, ConnectedServiceViewState>.from(
      _states.value,
    );
    for (final p in ConnectedMusicProvider.values) {
      final cur = next[p] ?? ConnectedServiceViewState(provider: p);
      final c = counts[p.apiKey];
      next[p] = cur.copyWith(
        hydration: HydrationProgress(
          queuedCount: c?.queued ?? 0,
          completedCount: c?.completed ?? 0,
          failedCount: c?.failed ?? 0,
          paused: _hydrationPaused,
          activeTitle: _activeHydratingProvider == p
              ? _activeHydratingTitle
              : null,
          estimatedRemaining: _estimateRemaining(c?.queued ?? 0),
        ),
      );
    }
    _states.value = Map.unmodifiable(next);
  }

  /// Validates freshly acquired [creds] locally and fetches Liked Songs count +
  /// Playlists so the user can pick checkboxes before importing.
  Future<RemoteCatalogOverview> previewConnection(
    StoredServiceCredentials creds,
  ) async {
    final connector = _connectors[creds.provider];
    if (connector == null) {
      throw StateError('No connector registered for ${creds.provider}');
    }
    return connector.fetchOverview(creds);
  }

  /// Re-fetches the live remote overview (`Liked Songs` count + current
  /// playlists) for an already-connected provider so the user can edit their
  /// checkboxes anytime.
  Future<RemoteCatalogOverview> fetchOverviewForConnected(
    ConnectedMusicProvider provider,
  ) async {
    final creds = await _vault.read(_ownerKey, provider);
    if (creds == null) {
      throw StateError('No stored credentials for ${provider.apiKey}');
    }
    return previewConnection(creds);
  }

  /// Saves the verified connection + checkbox scope and runs the initial import.
  Future<ConnectedSyncOutcome> saveConnectionAndSync({
    required StoredServiceCredentials credentials,
    required ConnectedAccountProfile profile,
    required ConnectedSyncScope scope,
  }) async {
    final owner = _ownerKey;
    final provider = credentials.provider;
    await _vault.write(owner, credentials);
    await _prefs.setString(
      _profilePrefKey(owner, provider),
      jsonEncode(profile.toJson()),
    );
    await _prefs.setString(_scopePrefKey(owner, provider), scope.encode());
    _mutateProvider(
      provider,
      (s) => s.copyWith(profile: profile, scope: scope, clearError: true),
    );
    return syncProvider(provider, manual: true);
  }

  /// Updates the checkbox scope (`syncLikes`, `selectedPlaylists`,
  /// `autoSyncEnabled`) and immediately imports any newly selected items.
  Future<ConnectedSyncOutcome> updateScopeAndSync(
    ConnectedMusicProvider provider,
    ConnectedSyncScope nextScope,
  ) async {
    final owner = _ownerKey;
    final currentScope = _states.value[provider]?.scope;
    final mergedScope = nextScope.copyWith(
      playlistLocalIds: {
        ...?currentScope?.playlistLocalIds,
        ...nextScope.playlistLocalIds,
      },
    );
    await _prefs.setString(
      _scopePrefKey(owner, provider),
      mergedScope.encode(),
    );
    _mutateProvider(provider, (s) => s.copyWith(scope: mergedScope));
    return syncProvider(provider, manual: true);
  }

  /// Toggles `Автоматически добавлять новые треки` directly from the Settings
  /// card without opening the modal.
  Future<void> setAutoSyncEnabled(
    ConnectedMusicProvider provider,
    bool enabled,
  ) async {
    final owner = _ownerKey;
    final cur = _states.value[provider];
    if (cur == null) return;
    final updated = cur.scope.copyWith(autoSyncEnabled: enabled);
    await _prefs.setString(_scopePrefKey(owner, provider), updated.encode());
    _mutateProvider(provider, (s) => s.copyWith(scope: updated));
    if (enabled && cur.isConnected) {
      unawaited(syncProvider(provider, manual: false));
    }
  }

  Future<void> setHydrationPaused(bool paused) async {
    _hydrationPaused = paused;
    await _prefs.setBool(_pausedPrefKey(_ownerKey), paused);
    await _refreshHydrationCounts();
    if (!paused) _kickHydrationWorker();
  }

  Future<void> retryFailedHydration(ConnectedMusicProvider provider) async {
    await _store.retryFailedJobs(
      ownerKey: _ownerKey,
      provider: provider.apiKey,
    );
    if (_hydrationPaused) {
      _hydrationPaused = false;
      await _prefs.setBool(_pausedPrefKey(_ownerKey), false);
    }
    await _refreshHydrationCounts();
    _kickHydrationWorker();
  }

  /// Disconnects [provider], wiping stored tokens/cookies from secure storage
  /// while keeping all already-imported tracks and playlists in OwlSonic.
  Future<void> disconnect(ConnectedMusicProvider provider) async {
    final owner = _ownerKey;
    await _vault.delete(owner, provider);
    await _prefs.remove(_profilePrefKey(owner, provider));
    await _prefs.remove(_scopePrefKey(owner, provider));
    await _prefs.remove(_lastSyncPrefKey(owner, provider));
    _mutateProvider(
      provider,
      (_) => ConnectedServiceViewState(provider: provider),
    );
  }

  Future<void> runAutoSyncPass() async {
    for (final p in ConnectedMusicProvider.values) {
      if (_disposed) return;
      final st = _states.value[p];
      if (st == null ||
          !st.isConnected ||
          !st.scope.autoSyncEnabled ||
          !st.scope.hasAnySelection) {
        continue;
      }
      try {
        await syncProvider(p, manual: false);
      } catch (e) {
        await AppLogger.warning(
          'Auto-sync pass failed for ${p.apiKey}: $e',
          operation: 'connected.autoSync',
        );
      }
    }
  }

  /// Runs a delta (or full rescan when [rescanSkipped] is true) import for
  /// [provider]. Safe against concurrent calls per provider.
  Future<ConnectedSyncOutcome> syncProvider(
    ConnectedMusicProvider provider, {
    bool manual = true,
    bool rescanSkipped = false,
  }) async {
    if (_syncInFlight.contains(provider)) {
      return const ConnectedSyncOutcome(
        addedTracks: 0,
        claimedZeroUpload: 0,
        queuedForHydration: 0,
        playlistsUpdated: 0,
      );
    }
    final owner = _ownerKey;
    final state = _states.value[provider];
    final profile = state?.profile;
    final scope = state?.scope ?? const ConnectedSyncScope();
    if (profile == null) {
      throw StateError('Provider ${provider.apiKey} is not connected');
    }

    final creds = await _vault.read(owner, provider);
    if (creds == null) {
      _mutateProvider(
        provider,
        (s) => s.copyWith(lastError: 'connectedServices.authExpired'),
      );
      throw StateError('Missing credentials for ${provider.apiKey}');
    }

    final connector = _connectors[provider]!;
    _syncInFlight.add(provider);
    _mutateProvider(
      provider,
      (s) => s.copyWith(syncing: true, clearError: true),
    );

    try {
      if (rescanSkipped) {
        await _store.clearSeenForProvider(
          ownerKey: owner,
          provider: provider.apiKey,
        );
      }

      final remote = await connector.fetchSelectedCatalog(
        creds,
        profile: profile,
        includeLikes: scope.syncLikes,
        playlists: scope.selectedPlaylists,
      );

      final seenLikes = scope.syncLikes
          ? await _store.loadSeenMap(
              ownerKey: owner,
              provider: provider.apiKey,
              scopeKey: 'likes',
            )
          : const <String, String>{};

      final seenByPlaylist = <String, Map<String, String>>{};
      for (final pl in scope.selectedPlaylists) {
        seenByPlaylist[pl.id] = await _store.loadSeenMap(
          ownerKey: owner,
          provider: provider.apiKey,
          scopeKey: 'playlist:${pl.id}',
        );
      }

      final globalRemoteToLocal = await _store.loadGlobalRemoteToLocalMap(
        ownerKey: owner,
        provider: provider.apiKey,
      );

      // Collect unique remote tracks that actually need to be materialized/linked
      // in this delta pass.
      final deltaRemoteById = <String, RemoteTrackItem>{};
      final likedRemoteIds = <String>{};

      if (scope.syncLikes) {
        for (final t in remote.likedTracks) {
          if (!seenLikes.containsKey(t.remoteId)) {
            deltaRemoteById[t.remoteId] = t;
            likedRemoteIds.add(t.remoteId);
          }
        }
      }
      for (final entry in remote.playlistTracks.entries) {
        final seenInPl = seenByPlaylist[entry.key] ?? const {};
        for (final t in entry.value.tracks) {
          if (!seenInPl.containsKey(t.remoteId)) {
            deltaRemoteById.putIfAbsent(t.remoteId, () => t);
          }
        }
      }

      // Index existing library tracks so we never duplicate songs the user
      // already owns locally or in OwlSonic Cloud.
      final existingTracks = await _tracks.getTracks();
      final existingById = {for (final t in existingTracks) t.id: t};
      final existingByIdentity = <String, Track>{};
      final existingByNormMeta = <String, Track>{};
      for (final t in existingTracks) {
        if (t.contentIdentity != null && t.contentIdentity!.isNotEmpty) {
          existingByIdentity[t.contentIdentity!] = t;
        }
        final normKey = _normMetaKey(
          t.artists.map((a) => a.name).join(', '),
          t.title,
        );
        if (normKey != null) {
          existingByNormMeta.putIfAbsent(normKey, () => t);
        }
      }

      final resolvedLocalTrackId = <String, String>{};
      final candidatesToCreate = <String, ({String trackId, RemoteTrackItem item})>{};

      for (final entry in deltaRemoteById.entries) {
        final remoteId = entry.key;
        final item = entry.value;

        // 1. Check if this remoteId was already imported via another scope.
        final prevLocalId = globalRemoteToLocal[remoteId];
        if (prevLocalId != null && existingById.containsKey(prevLocalId)) {
          resolvedLocalTrackId[remoteId] = prevLocalId;
          continue;
        }
        // 2. Check exact content identity or normalized `(artist, title)`.
        final identityKey = '${provider.apiKey}:$remoteId';
        final match =
            existingByIdentity[identityKey] ??
            (item.directSoundcloudTrackId != null
                ? existingByIdentity['soundcloud:${item.directSoundcloudTrackId}']
                : null) ??
            (_normMetaKey(item.joinedArtists, item.title) != null
                ? existingByNormMeta[_normMetaKey(item.joinedArtists, item.title)!]
                : null);

        if (match != null) {
          resolvedLocalTrackId[remoteId] = match.id;
          continue;
        }

        candidatesToCreate[remoteId] = (trackId: _uuid.v7(), item: item);
      }

      // Phase 1A: Batch-claim against OwlSonic shared audio pool (`0 MB` upload).
      var claimedCount = 0;
      final claimer = _batchClaimer;
      final claimedByRemoteId = <String, CloudLibraryItem>{};
      if (claimer != null &&
          _accountTrackService.isCloudSignedIn &&
          candidatesToCreate.isNotEmpty) {
        try {
          final batchCandidates = [
            for (final e in candidatesToCreate.entries)
              ProviderBatchClaimCandidate(
                clientRef: e.key,
                trackId: e.value.trackId,
                provider: provider.apiKey,
                providerTrackId: e.value.item.directSoundcloudTrackId ?? e.key,
                title: e.value.item.title,
                artistName: e.value.item.joinedArtists.isEmpty
                    ? null
                    : e.value.item.joinedArtists,
                albumTitle: e.value.item.album,
                durationMs: e.value.item.duration.inMilliseconds > 0
                    ? e.value.item.duration.inMilliseconds
                    : null,
                year: e.value.item.year,
                favorite: likedRemoteIds.contains(e.key),
              ),
          ];
          claimedByRemoteId.addAll(await claimer.claimBatch(batchCandidates));
        } catch (e) {
          await AppLogger.warning(
            'Batch claim skipped, falling back to local materialization: $e',
            operation: 'connected.batchClaim',
          );
        }
      }

      // Materialize claimed items + pending stream-ready local tracks.
      final hydrationJobs = <QueuedHydrationJob>[];
      var addedTracksCount = 0;
      final baseNow = DateTime.now();
      var orderOffset = 0;

      for (final entry in candidatesToCreate.entries) {
        final remoteId = entry.key;
        final desiredId = entry.value.trackId;
        final item = entry.value.item;
        final isLiked = likedRemoteIds.contains(remoteId);
        final claimed = claimedByRemoteId[remoteId];

        if (claimed != null) {
          claimedCount++;
          addedTracksCount++;
          await _cloudLocal.upsertClaimedProviderItem(
            claimed,
            provider: provider.apiKey,
            providerTrackId: remoteId,
            providerUrl: item.directStreamUrl,
            fallbackArtworkUrl: item.artworkUrl,
          );
          if (isLiked) {
            await _trackLocal.setTrackLikeLevel(
              claimed.id,
              TrackLikeLevel.liked.value,
            );
          }
          resolvedLocalTrackId[remoteId] = claimed.id;
          continue;
        }

        // Phase 1B: Instant local materialization (immediately visible & playable).
        final addedAt =
            item.addedAt ??
            baseNow.subtract(Duration(milliseconds: orderOffset++));

        final String mediaType;
        final String mediaId;
        final String mediaUrl;
        if (item.directSoundcloudTrackId != null &&
            item.directSoundcloudTrackId!.isNotEmpty) {
          mediaType = SourceType.soundcloud.name;
          mediaId = item.directSoundcloudTrackId!;
          mediaUrl =
              item.directStreamUrl ??
              'https://soundcloud.com/tracks/${item.directSoundcloudTrackId}';
        } else {
          mediaType = SourceType.spotify.name;
          mediaId = CatalogQueryStreamResolver.encodePayload(
            trackId: desiredId,
            query: item.searchQuery,
            durationMs: item.duration.inMilliseconds,
          );
          mediaUrl = 'owlsonic-catalog://${provider.apiKey}/$remoteId';
        }

        final sourceType = switch (provider) {
          ConnectedMusicProvider.soundcloud => SourceType.soundcloud.name,
          ConnectedMusicProvider.spotify => SourceType.spotify.name,
          ConnectedMusicProvider.yandexMusic => SourceType.unknown.name,
        };

        final dto = TrackDto(
          id: desiredId,
          contentIdentity: '${provider.apiKey}:$remoteId',
          title: item.title,
          filePath: null,
          artists: [
            if (item.artists.isEmpty)
              ArtistDto(id: '${provider.apiKey}:unknown', name: 'Unknown Artist')
            else
              for (final name in item.artists)
                ArtistDto(
                  id: 'artist:${name.trim().toLowerCase()}',
                  name: name,
                ),
          ],
          durationMs: item.duration.inMilliseconds > 0
              ? item.duration.inMilliseconds
              : null,
          sourceType: sourceType,
          originalUrl: item.directStreamUrl ?? mediaUrl,
          addedAt: addedAt,
          album: item.album,
          imageUrl: item.artworkUrl,
          mediaSourceType: mediaType,
          mediaSourceId: mediaId,
          mediaSourceUrl: mediaUrl,
          likeLevel: isLiked
              ? TrackLikeLevel.liked.value
              : TrackLikeLevel.none.value,
        );
        await _trackLocal.saveTrack(dto);
        addedTracksCount++;
        resolvedLocalTrackId[remoteId] = desiredId;

        hydrationJobs.add(
          QueuedHydrationJob(
            trackId: desiredId,
            ownerKey: owner,
            provider: provider.apiKey,
            remoteTrackId: remoteId,
            title: item.title,
            artist: item.joinedArtists,
            album: item.album,
            durationMs: item.duration.inMilliseconds,
            artworkUrl: item.artworkUrl,
            year: item.year,
            directStreamUrl: item.directStreamUrl,
            priority: isLiked ? 10 : 0,
            attempts: 0,
          ),
        );
      }

      // Ensure already-existing tracks that are newly liked in remote get liked
      // in OwlSonic too (without downgrading existing superlikes/likes).
      for (final remoteId in likedRemoteIds) {
        final localId = resolvedLocalTrackId[remoteId];
        if (localId == null) continue;
        final existing = existingById[localId];
        if (existing != null && existing.likeLevel == TrackLikeLevel.none) {
          await _trackLocal.setTrackLikeLevel(
            localId,
            TrackLikeLevel.liked.value,
          );
        }
      }

      if (scope.syncLikes && remote.likedTracks.isNotEmpty) {
        await _store.markSeenBatch(
          ownerKey: owner,
          provider: provider.apiKey,
          scopeKey: 'likes',
          remoteToLocalIds: {
            for (final t in remote.likedTracks)
              t.remoteId: ?resolvedLocalTrackId[t.remoteId],
          },
        );
      }

      // Materialize / append selected Playlists!
      final updatedPlaylistLocalIds = Map<String, String>.from(
        scope.playlistLocalIds,
      );
      var playlistsUpdatedCount = 0;

      for (final entry in remote.playlistTracks.entries) {
        final remotePlId = entry.key;
        final plSummary = entry.value.summary;
        final remotePlTracks = entry.value.tracks;

        var localPlId = updatedPlaylistLocalIds[remotePlId];
        Playlist? existingPl = localPlId != null
            ? await _playlists.getPlaylistById(localPlId)
            : null;

        final orderedLocalIds = <String>[];
        final seenInOrder = <String>{};
        for (final rt in remotePlTracks) {
          final lid =
              resolvedLocalTrackId[rt.remoteId] ??
              seenByPlaylist[remotePlId]?[rt.remoteId] ??
              globalRemoteToLocal[rt.remoteId];
          if (lid != null && seenInOrder.add(lid)) {
            orderedLocalIds.add(lid);
          }
        }

        if (existingPl == null) {
          localPlId = _uuid.v7();
          updatedPlaylistLocalIds[remotePlId] = localPlId;
          await _playlists.createPlaylist(
            Playlist(
              id: localPlId,
              name: plSummary.title,
              trackIds: orderedLocalIds,
              createdAt: DateTime.now(),
              imageUrl: plSummary.artworkUrl,
            ),
          );
          playlistsUpdatedCount++;
        } else {
          final currentSet = existingPl.trackIds.toSet();
          final seenMapForPl = seenByPlaylist[remotePlId] ?? const {};
          var appended = false;
          for (final rt in remotePlTracks) {
            if (seenMapForPl.containsKey(rt.remoteId)) continue;
            final lid = resolvedLocalTrackId[rt.remoteId];
            if (lid != null && currentSet.add(lid)) {
              await _playlists.addTrackToPlaylist(existingPl.id, lid);
              appended = true;
            }
          }
          if (appended) playlistsUpdatedCount++;
        }

        await _store.markSeenBatch(
          ownerKey: owner,
          provider: provider.apiKey,
          scopeKey: 'playlist:$remotePlId',
          remoteToLocalIds: {
            for (final rt in remotePlTracks)
              rt.remoteId:
                  ?(resolvedLocalTrackId[rt.remoteId] ??
                      seenByPlaylist[remotePlId]?[rt.remoteId] ??
                      globalRemoteToLocal[rt.remoteId]),
          },
        );
      }

      if (hydrationJobs.isNotEmpty) {
        await _store.enqueueHydrationBatch(hydrationJobs);
      }

      final syncedAt = DateTime.now();
      final finalScope = scope.copyWith(
        playlistLocalIds: updatedPlaylistLocalIds,
      );
      await _prefs.setString(_scopePrefKey(owner, provider), finalScope.encode());
      await _prefs.setInt(
        _lastSyncPrefKey(owner, provider),
        syncedAt.millisecondsSinceEpoch,
      );

      _mutateProvider(
        provider,
        (s) => s.copyWith(
          scope: finalScope,
          syncing: false,
          lastSyncedAt: syncedAt,
          lastAddedCount: addedTracksCount,
          clearError: true,
        ),
      );

      await _refreshHydrationCounts();
      if (addedTracksCount > 0 || playlistsUpdatedCount > 0) {
        _onLibraryMutated?.call();
      }
      if (_playlistSync != null && _accountTrackService.isCloudSignedIn) {
        unawaited(_playlistSync.reconcile());
      }
      _kickHydrationWorker();

      return ConnectedSyncOutcome(
        addedTracks: addedTracksCount,
        claimedZeroUpload: claimedCount,
        queuedForHydration: hydrationJobs.length,
        playlistsUpdated: playlistsUpdatedCount,
      );
    } catch (e) {
      _mutateProvider(
        provider,
        (s) => s.copyWith(syncing: false, lastError: e.toString()),
      );
      rethrow;
    } finally {
      _syncInFlight.remove(provider);
    }
  }

  /// Called by [CatalogQueryStreamResolver] when a user starts playing a
  /// pending imported track so it jumps to #1 in the R2 hydration queue!
  void prioritizeTrack(String trackId) {
    unawaited(
      _store.prioritizeTrack(trackId).then((_) => _kickHydrationWorker()),
    );
  }

  /// Caches the resolved SoundCloud/YouTube `MediaLocator` onto the local
  /// `Track` row so future plays skip searching completely even before R2 upload.
  void stampResolvedMedia(String trackId, MediaLocator media) {
    unawaited(() async {
      try {
        final existing = await _tracks.getTrackById(trackId);
        if (existing == null || existing.isCloudTrack) return;
        await _tracks.updateMetadata(
          existing.copyWith(
            source: existing.source.copyWith(media: media),
          ),
        );
      } catch (_) {}
    }());
  }

  void _kickHydrationWorker() {
    if (_disposed ||
        _workerRunning ||
        _hydrationPaused ||
        !_accountTrackService.isCloudSignedIn) {
      return;
    }
    _workerRunning = true;
    unawaited(_runHydrationLoop());
  }

  Future<void> _runHydrationLoop() async {
    var syncedSincePlaylistReconcile = 0;
    try {
      while (!_disposed &&
          !_hydrationPaused &&
          _accountTrackService.isCloudSignedIn) {
        final owner = _ownerKey;
        final job = await _store.peekNextJob(ownerKey: owner);
        if (job == null) break;

        final provEnum = ConnectedMusicProvider.fromKey(job.provider);
        _activeHydratingProvider = provEnum;
        _activeHydratingTitle = job.artist.isEmpty
            ? job.title
            : '${job.artist} — ${job.title}';
        await _refreshHydrationCounts();

        var usedYoutube = false;
        final jobWatch = Stopwatch()..start();
        try {
          final existing = await _tracks.getTrackById(job.trackId);
          if (existing == null || existing.isCloudTrack) {
            // Deleted by user or already promoted to cloud!
            await _store.markJobDone(job.trackId);
            continue;
          }

          final preview = await _resolveHydrationPreview(job);
          if (preview == null) {
            await _store.markJobAttemptFailed(job.trackId);
            continue;
          }
          usedYoutube = preview.source == SourceType.youtube;

          await _accountTrackService.addToAccount(
            preview,
            pendingTrackId: job.trackId,
          );
          await _store.markJobDone(job.trackId);
          jobWatch.stop();
          final elapsedSec = (jobWatch.elapsedMilliseconds / 1000.0)
              .clamp(1.0, 45.0)
              .toDouble();
          _avgSecondsPerTrack = _completedSamples == 0
              ? elapsedSec
              : (_avgSecondsPerTrack * 0.7) + (elapsedSec * 0.3);
          _completedSamples++;
          syncedSincePlaylistReconcile++;

          if (syncedSincePlaylistReconcile >= 5 && _playlistSync != null) {
            syncedSincePlaylistReconcile = 0;
            unawaited(_playlistSync.reconcile());
          }
        } catch (e) {
          await AppLogger.warning(
            'Hydration job failed for ${job.trackId} (${job.title}): $e',
            operation: 'connected.hydrate',
          );
          await _store.markJobAttemptFailed(job.trackId);
        }

        if (usedYoutube && !_disposed && !_hydrationPaused) {
          await Future<void>.delayed(_youtubeHydrationSpacing);
        } else {
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
      }
    } finally {
      _activeHydratingProvider = null;
      _activeHydratingTitle = null;
      _workerRunning = false;
      if (!_disposed) {
        await _refreshHydrationCounts();
        if (syncedSincePlaylistReconcile > 0 && _playlistSync != null) {
          unawaited(_playlistSync.reconcile());
        }
      }
    }
  }

  Future<TrackPreview?> _resolveHydrationPreview(QueuedHydrationJob job) async {
    if (job.provider == ConnectedMusicProvider.soundcloud.apiKey &&
        job.directStreamUrl != null &&
        job.directStreamUrl!.isNotEmpty) {
      return TrackPreview(
        id: job.remoteTrackId,
        title: job.title,
        artist: job.artist,
        album: job.album,
        artworkUrl: job.artworkUrl,
        duration: job.durationMs > 0
            ? Duration(milliseconds: job.durationMs)
            : null,
        source: SourceType.soundcloud,
        originalUrl: job.directStreamUrl!,
        year: job.year,
        urlFile: job.directStreamUrl!,
      );
    }

    final query = job.artist.trim().isEmpty
        ? job.title
        : '${job.artist} - ${job.title}';

    // SoundCloud-first (`searchFastTrack`) avoids YouTube `botCheck` on bulk
    // 1,000+ track imports!
    var candidates = await _search.searchFastTrack(query);
    if (candidates.isEmpty) {
      candidates = await _search.searchExternal(query);
    }
    final chosen = CatalogQueryStreamResolver.pickBestMatch(
      candidates,
      job.durationMs,
    );
    if (chosen == null) return null;

    return chosen.copyWith(
      title: job.title,
      artist: job.artist.isEmpty ? chosen.artist : job.artist,
      album: job.album ?? chosen.album,
      artworkUrl: job.artworkUrl ?? chosen.artworkUrl,
      year: job.year ?? chosen.year,
    );
  }

  static String? _normMetaKey(String artist, String title) {
    String clean(String s) => s
        .toLowerCase()
        .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ')
        .trim();
    final t = clean(title);
    if (t.isEmpty) return null;
    final a = clean(artist);
    return '$a|$t';
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _autoSyncTimer?.cancel();
    _scope.removeListener(_onScopeChanged);
    _states.dispose();
  }
}
