import 'dart:convert';

import 'package:equatable/equatable.dart';

enum ConnectedMusicProvider {
  spotify('spotify', 'Spotify'),
  yandexMusic('yandex_music', 'Yandex Music'),
  soundcloud('soundcloud', 'SoundCloud');

  const ConnectedMusicProvider(this.apiKey, this.fallbackTitle);

  final String apiKey;
  final String fallbackTitle;

  static ConnectedMusicProvider? fromKey(String? raw) {
    for (final p in values) {
      if (p.apiKey == raw || p.name == raw) return p;
    }
    return null;
  }
}

class ConnectedAccountProfile extends Equatable {
  const ConnectedAccountProfile({
    required this.provider,
    required this.userId,
    required this.displayName,
    this.handle,
    this.avatarUrl,
    this.isPublicLinkOnly = false,
  });

  final ConnectedMusicProvider provider;
  final String userId;
  final String displayName;
  final String? handle;
  final String? avatarUrl;
  final bool isPublicLinkOnly;

  Map<String, dynamic> toJson() => {
    'provider': provider.apiKey,
    'userId': userId,
    'displayName': displayName,
    'handle': handle,
    'avatarUrl': avatarUrl,
    'isPublicLinkOnly': isPublicLinkOnly,
  };

  factory ConnectedAccountProfile.fromJson(Map<String, dynamic> json) =>
      ConnectedAccountProfile(
        provider:
            ConnectedMusicProvider.fromKey(json['provider'] as String?) ??
            ConnectedMusicProvider.spotify,
        userId: json['userId']?.toString() ?? '',
        displayName: json['displayName']?.toString() ?? '',
        handle: json['handle'] as String?,
        avatarUrl: json['avatarUrl'] as String?,
        isPublicLinkOnly: json['isPublicLinkOnly'] as bool? ?? false,
      );

  @override
  List<Object?> get props => [
    provider,
    userId,
    displayName,
    handle,
    avatarUrl,
    isPublicLinkOnly,
  ];
}

class RemotePlaylistSummary extends Equatable {
  const RemotePlaylistSummary({
    required this.id,
    required this.title,
    required this.trackCount,
    this.artworkUrl,
    this.ownerId,
    this.extraToken,
  });

  final String id;
  final String title;
  final int trackCount;
  final String? artworkUrl;
  final String? ownerId;
  final String? extraToken;

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'trackCount': trackCount,
    'artworkUrl': artworkUrl,
    'ownerId': ownerId,
    'extraToken': extraToken,
  };

  factory RemotePlaylistSummary.fromJson(Map<String, dynamic> json) =>
      RemotePlaylistSummary(
        id: json['id']?.toString() ?? '',
        title: json['title']?.toString() ?? '',
        trackCount: (json['trackCount'] as num?)?.toInt() ?? 0,
        artworkUrl: json['artworkUrl'] as String?,
        ownerId: json['ownerId'] as String?,
        extraToken: json['extraToken'] as String?,
      );

  @override
  List<Object?> get props => [
    id,
    title,
    trackCount,
    artworkUrl,
    ownerId,
    extraToken,
  ];
}

class RemoteCatalogOverview extends Equatable {
  const RemoteCatalogOverview({
    required this.profile,
    required this.likedCount,
    required this.playlists,
  });

  final ConnectedAccountProfile profile;
  final int likedCount;
  final List<RemotePlaylistSummary> playlists;

  @override
  List<Object?> get props => [profile, likedCount, playlists];
}

class RemoteTrackItem extends Equatable {
  const RemoteTrackItem({
    required this.remoteId,
    required this.title,
    required this.artists,
    this.album,
    this.duration = Duration.zero,
    this.artworkUrl,
    this.year,
    this.directStreamUrl,
    this.directSoundcloudTrackId,
    this.addedAt,
  });

  final String remoteId;
  final String title;
  final List<String> artists;
  final String? album;
  final Duration duration;
  final String? artworkUrl;
  final int? year;

  /// Populated for SoundCloud items where the canonical track permalink/id is
  /// already directly streamable without searching.
  final String? directStreamUrl;
  final String? directSoundcloudTrackId;
  final DateTime? addedAt;

  String get primaryArtist => artists.isEmpty ? '' : artists.first;
  String get joinedArtists => artists.join(', ');

  String get searchQuery {
    final artist = joinedArtists.trim();
    return artist.isEmpty ? title : '$artist - $title';
  }

  @override
  List<Object?> get props => [
    remoteId,
    title,
    artists,
    album,
    duration,
    artworkUrl,
    year,
    directStreamUrl,
    directSoundcloudTrackId,
    addedAt,
  ];
}

class RemoteSelectedCatalog {
  const RemoteSelectedCatalog({
    required this.likedTracks,
    required this.playlistTracks,
  });

  final List<RemoteTrackItem> likedTracks;

  /// Keyed by [RemotePlaylistSummary.id].
  final Map<String, ({RemotePlaylistSummary summary, List<RemoteTrackItem> tracks})>
  playlistTracks;
}

class ConnectedSyncScope extends Equatable {
  const ConnectedSyncScope({
    this.syncLikes = true,
    this.selectedPlaylists = const [],
    this.autoSyncEnabled = true,
    this.playlistLocalIds = const {},
  });

  final bool syncLikes;
  final List<RemotePlaylistSummary> selectedPlaylists;
  final bool autoSyncEnabled;

  /// Maps `remotePlaylistId -> owlsonicPlaylistUuidV7` so subsequent delta syncs
  /// append newly added tracks into the exact same OwlSonic playlist.
  final Map<String, String> playlistLocalIds;

  Set<String> get selectedPlaylistIds => {
    for (final p in selectedPlaylists) p.id,
  };

  bool get hasAnySelection => syncLikes || selectedPlaylists.isNotEmpty;

  ConnectedSyncScope copyWith({
    bool? syncLikes,
    List<RemotePlaylistSummary>? selectedPlaylists,
    bool? autoSyncEnabled,
    Map<String, String>? playlistLocalIds,
  }) => ConnectedSyncScope(
    syncLikes: syncLikes ?? this.syncLikes,
    selectedPlaylists: selectedPlaylists ?? this.selectedPlaylists,
    autoSyncEnabled: autoSyncEnabled ?? this.autoSyncEnabled,
    playlistLocalIds: playlistLocalIds ?? this.playlistLocalIds,
  );

  Map<String, dynamic> toJson() => {
    'syncLikes': syncLikes,
    'selectedPlaylists': [for (final p in selectedPlaylists) p.toJson()],
    'autoSyncEnabled': autoSyncEnabled,
    'playlistLocalIds': playlistLocalIds,
  };

  factory ConnectedSyncScope.fromJson(Map<String, dynamic> json) {
    final rawPlaylists = json['selectedPlaylists'];
    final rawMap = json['playlistLocalIds'];
    return ConnectedSyncScope(
      syncLikes: json['syncLikes'] as bool? ?? true,
      selectedPlaylists: [
        if (rawPlaylists is List)
          for (final e in rawPlaylists)
            if (e is Map<String, dynamic>)
              RemotePlaylistSummary.fromJson(e)
            else if (e is Map)
              RemotePlaylistSummary.fromJson(Map<String, dynamic>.from(e)),
      ],
      autoSyncEnabled: json['autoSyncEnabled'] as bool? ?? true,
      playlistLocalIds: {
        if (rawMap is Map)
          for (final entry in rawMap.entries)
            entry.key.toString(): entry.value.toString(),
      },
    );
  }

  String encode() => jsonEncode(toJson());

  static ConnectedSyncScope decode(String? raw) {
    if (raw == null || raw.isEmpty) return const ConnectedSyncScope();
    try {
      final map = jsonDecode(raw);
      if (map is Map<String, dynamic>) return ConnectedSyncScope.fromJson(map);
      if (map is Map) {
        return ConnectedSyncScope.fromJson(Map<String, dynamic>.from(map));
      }
    } catch (_) {}
    return const ConnectedSyncScope();
  }

  @override
  List<Object?> get props => [
    syncLikes,
    selectedPlaylists,
    autoSyncEnabled,
    playlistLocalIds,
  ];
}

class HydrationProgress extends Equatable {
  const HydrationProgress({
    this.queuedCount = 0,
    this.completedCount = 0,
    this.failedCount = 0,
    this.paused = false,
    this.activeTitle,
    this.estimatedRemaining,
  });

  final int queuedCount;
  final int completedCount;
  final int failedCount;
  final bool paused;
  final String? activeTitle;
  final Duration? estimatedRemaining;

  int get totalTracked => queuedCount + completedCount + failedCount;
  bool get hasPendingWork => queuedCount > 0 || activeTitle != null;
  double get fraction =>
      totalTracked <= 0 ? 1.0 : (completedCount / totalTracked).clamp(0.0, 1.0);

  @override
  List<Object?> get props => [
    queuedCount,
    completedCount,
    failedCount,
    paused,
    activeTitle,
    estimatedRemaining,
  ];
}

class ConnectedServiceViewState extends Equatable {
  const ConnectedServiceViewState({
    required this.provider,
    this.profile,
    this.scope = const ConnectedSyncScope(),
    this.syncing = false,
    this.lastSyncedAt,
    this.lastAddedCount,
    this.lastError,
    this.hydration = const HydrationProgress(),
  });

  final ConnectedMusicProvider provider;
  final ConnectedAccountProfile? profile;
  final ConnectedSyncScope scope;
  final bool syncing;
  final DateTime? lastSyncedAt;
  final int? lastAddedCount;
  final String? lastError;
  final HydrationProgress hydration;

  bool get isConnected => profile != null;

  ConnectedServiceViewState copyWith({
    ConnectedAccountProfile? profile,
    bool clearProfile = false,
    ConnectedSyncScope? scope,
    bool? syncing,
    DateTime? lastSyncedAt,
    bool clearLastSyncedAt = false,
    int? lastAddedCount,
    bool clearLastAddedCount = false,
    String? lastError,
    bool clearError = false,
    HydrationProgress? hydration,
  }) => ConnectedServiceViewState(
    provider: provider,
    profile: clearProfile ? null : (profile ?? this.profile),
    scope: scope ?? this.scope,
    syncing: syncing ?? this.syncing,
    lastSyncedAt: clearLastSyncedAt
        ? null
        : (lastSyncedAt ?? this.lastSyncedAt),
    lastAddedCount: clearLastAddedCount
        ? null
        : (lastAddedCount ?? this.lastAddedCount),
    lastError: clearError ? null : (lastError ?? this.lastError),
    hydration: hydration ?? this.hydration,
  );

  @override
  List<Object?> get props => [
    provider,
    profile,
    scope,
    syncing,
    lastSyncedAt,
    lastAddedCount,
    lastError,
    hydration,
  ];
}

/// Stored locally in `FlutterSecureStorage` only — never sent to OwlSonic API.
class StoredServiceCredentials {
  const StoredServiceCredentials({
    required this.provider,
    required this.secret,
    this.secondarySecret,
    this.isPublicLink = false,
  });

  final ConnectedMusicProvider provider;

  /// Access token / OAuth token / `sp_dc` cookie / public profile URL.
  final String secret;

  /// Optional cached short-lived bearer or user ID.
  final String? secondarySecret;
  final bool isPublicLink;

  Map<String, dynamic> toJson() => {
    'provider': provider.apiKey,
    'secret': secret,
    'secondarySecret': secondarySecret,
    'isPublicLink': isPublicLink,
  };

  factory StoredServiceCredentials.fromJson(Map<String, dynamic> json) =>
      StoredServiceCredentials(
        provider:
            ConnectedMusicProvider.fromKey(json['provider'] as String?) ??
            ConnectedMusicProvider.spotify,
        secret: json['secret']?.toString() ?? '',
        secondarySecret: json['secondarySecret'] as String?,
        isPublicLink: json['isPublicLink'] as bool? ?? false,
      );
}

abstract interface class ExternalMusicAccountConnector {
  ConnectedMusicProvider get provider;

  Future<RemoteCatalogOverview> fetchOverview(StoredServiceCredentials creds);

  Future<RemoteSelectedCatalog> fetchSelectedCatalog(
    StoredServiceCredentials creds, {
    required ConnectedAccountProfile profile,
    required bool includeLikes,
    required List<RemotePlaylistSummary> playlists,
  });
}
