import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/layers/domain/entities/connected_accounts/connected_account_models.dart';

class _SpotifyAuxMeta {
  const _SpotifyAuxMeta({
    this.spDc,
    this.bearer,
    this.clientToken,
    this.overviewJson,
  });

  final String? spDc;
  final String? bearer;
  final String? clientToken;
  final Map<String, dynamic>? overviewJson;

  static _SpotifyAuxMeta parse(String? raw) {
    if (raw == null || raw.trim().isEmpty) return const _SpotifyAuxMeta();
    final trimmed = raw.trim();
    if (trimmed.startsWith('{')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map) {
          final rawOv = decoded['overview'];
          return _SpotifyAuxMeta(
            spDc: decoded['spDc'] as String?,
            bearer: decoded['bearer'] as String?,
            clientToken: decoded['clientToken'] as String?,
            overviewJson: rawOv is Map
                ? Map<String, dynamic>.from(rawOv)
                : null,
          );
        }
      } catch (_) {}
    }
    return _SpotifyAuxMeta(spDc: trimmed);
  }
}

class SpotifyAccountConnector implements ExternalMusicAccountConnector {
  SpotifyAccountConnector({Dio? dio})
    : _dio =
          dio ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 15),
              receiveTimeout: const Duration(seconds: 30),
            ),
          );

  final Dio _dio;

  static const _macNativeAuthChannel = MethodChannel(
    'owlsonic/native_web_auth',
  );

  static const webLoginUrl =
      'https://accounts.spotify.com/login?continue=https%3A%2F%2Fopen.spotify.com%2F';

  static const _userAgent =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 14_5) '
      'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15';

  @override
  ConnectedMusicProvider get provider => ConnectedMusicProvider.spotify;

  Map<String, String> _buildHeaders({
    required String bearer,
    String? clientToken,
  }) => {
    'Authorization': 'Bearer $bearer',
    if (clientToken != null && clientToken.isNotEmpty)
      'client-token': clientToken,
    'Origin': 'https://open.spotify.com',
    'Referer': 'https://open.spotify.com/',
    'User-Agent': _userAgent,
    'Accept': 'application/json',
    'app-platform': 'WebPlayer',
  };

  RemoteCatalogOverview? _parseWebKitOverview(Map<String, dynamic>? ov) {
    if (ov == null) return null;
    final userId = ov['userId']?.toString().trim() ?? '';
    final displayName = ov['displayName']?.toString().trim() ?? '';
    if (userId.isEmpty && displayName.isEmpty) return null;
    final resolvedId = userId.isEmpty ? displayName : userId;
    final resolvedName = displayName.isEmpty ? resolvedId : displayName;
    final avatarUrl = ov['avatarUrl'] as String?;
    final likedCount = (ov['likedCount'] as num?)?.toInt() ?? 0;

    final playlists = <RemotePlaylistSummary>[];
    final rawPlaylists = ov['playlists'];
    if (rawPlaylists is List) {
      for (final raw in rawPlaylists) {
        if (raw is! Map) continue;
        final id = raw['id']?.toString().trim() ?? '';
        final title = raw['title']?.toString().trim() ?? '';
        if (id.isEmpty || title.isEmpty) continue;
        playlists.add(
          RemotePlaylistSummary(
            id: id,
            title: title,
            trackCount: (raw['trackCount'] as num?)?.toInt() ?? 0,
            artworkUrl: raw['artworkUrl'] as String?,
          ),
        );
      }
    }

    return RemoteCatalogOverview(
      profile: ConnectedAccountProfile(
        provider: ConnectedMusicProvider.spotify,
        userId: resolvedId,
        displayName: resolvedName,
        handle: resolvedId != resolvedName ? resolvedId : null,
        avatarUrl: avatarUrl?.isEmpty == true ? null : avatarUrl,
      ),
      likedCount: likedCount,
      playlists: playlists,
    );
  }

  @override
  Future<RemoteCatalogOverview> fetchOverview(
    StoredServiceCredentials creds,
  ) async {
    final aux = _SpotifyAuxMeta.parse(creds.secondarySecret);
    final spDc = aux.spDc;

    // 1. Try fresh live WebKit overview via `sp_dc` on macOS when re-opening
    //    scope settings, or use the overview captured right during login!
    if (aux.overviewJson != null) {
      final parsed = _parseWebKitOverview(aux.overviewJson);
      if (parsed != null &&
          (parsed.playlists.isNotEmpty || parsed.likedCount > 0)) {
        return parsed;
      }
    }

    final candidateBearer = aux.bearer ?? creds.secret.trim();
    if (candidateBearer.isNotEmpty && candidateBearer != spDc) {
      try {
        return await _fetchOverviewViaRest(
          bearer: candidateBearer,
          clientToken: aux.clientToken,
        );
      } catch (_) {
        // Fall through to native WebKit overview harvester if Web API is 403.
      }
    }

    if (spDc != null && spDc.isNotEmpty && !kIsWeb && Platform.isMacOS) {
      final harvested = await _macNativeAuthChannel
          .invokeMapMethod<String, dynamic>('spotifyOverview', {'spDc': spDc});
      final rawOv = harvested?['overview'];
      if (rawOv is Map) {
        final parsed = _parseWebKitOverview(Map<String, dynamic>.from(rawOv));
        if (parsed != null) return parsed;
      }
    }

    if (aux.overviewJson != null) {
      final fallbackParsed = _parseWebKitOverview(aux.overviewJson);
      if (fallbackParsed != null) return fallbackParsed;
    }

    throw const ValidationFailure('connectedServices.authExpired');
  }

  Future<RemoteCatalogOverview> _fetchOverviewViaRest({
    required String bearer,
    String? clientToken,
  }) async {
    final headers = _buildHeaders(bearer: bearer, clientToken: clientToken);
    final meRes = await _dio.get<Map<String, dynamic>>(
      'https://api.spotify.com/v1/me',
      options: Options(headers: headers),
    );
    final me = meRes.data ?? const {};
    final userId = me['id']?.toString() ?? '';
    if (userId.isEmpty) {
      throw const ValidationFailure('connectedServices.authExpired');
    }
    final displayName =
        (me['display_name'] as String?)?.trim().isNotEmpty == true
        ? (me['display_name'] as String).trim()
        : userId;
    final avatarUrl = _firstImageUrl(me['images']);

    final likesRes = await _dio.get<Map<String, dynamic>>(
      'https://api.spotify.com/v1/me/tracks',
      queryParameters: const {'limit': 1},
      options: Options(headers: headers),
    );
    final likedCount = (likesRes.data?['total'] as num?)?.toInt() ?? 0;

    final playlists = <RemotePlaylistSummary>[];
    String? nextUrl = 'https://api.spotify.com/v1/me/playlists?limit=50';
    var pages = 0;
    while (nextUrl != null && pages < 10) {
      pages++;
      final pageRes = await _dio.get<Map<String, dynamic>>(
        nextUrl,
        options: Options(headers: headers),
      );
      final page = pageRes.data ?? const {};
      final items = page['items'];
      if (items is List) {
        for (final raw in items) {
          if (raw is! Map) continue;
          final id = raw['id']?.toString();
          final name = (raw['name'] as String?)?.trim();
          if (id == null || id.isEmpty || name == null || name.isEmpty) {
            continue;
          }
          final tracksMeta = raw['tracks'] ?? raw['items'];
          final count = tracksMeta is Map
              ? ((tracksMeta['total'] as num?)?.toInt() ?? 0)
              : 0;
          playlists.add(
            RemotePlaylistSummary(
              id: id,
              title: name,
              trackCount: count,
              artworkUrl: _firstImageUrl(raw['images']),
              ownerId: raw['owner'] is Map
                  ? (raw['owner'] as Map)['id']?.toString()
                  : null,
            ),
          );
        }
      }
      nextUrl = page['next'] as String?;
    }

    return RemoteCatalogOverview(
      profile: ConnectedAccountProfile(
        provider: ConnectedMusicProvider.spotify,
        userId: userId,
        displayName: displayName,
        handle: userId != displayName ? userId : null,
        avatarUrl: avatarUrl,
      ),
      likedCount: likedCount,
      playlists: playlists,
    );
  }

  @override
  Future<RemoteSelectedCatalog> fetchSelectedCatalog(
    StoredServiceCredentials creds, {
    required ConnectedAccountProfile profile,
    required bool includeLikes,
    required List<RemotePlaylistSummary> playlists,
  }) async {
    final aux = _SpotifyAuxMeta.parse(creds.secondarySecret);
    final spDc =
        aux.spDc ?? (creds.secret.trim().isNotEmpty ? creds.secret.trim() : null);
    final candidateBearer = aux.bearer ?? creds.secret.trim();

    // 1. Try fast REST API first if we have a distinct bearer token.
    if (candidateBearer.isNotEmpty && candidateBearer != spDc) {
      try {
        final likedTracks = includeLikes
            ? await _fetchPaginatedRestTracks(
                bearer: candidateBearer,
                clientToken: aux.clientToken,
                initialUrl: 'https://api.spotify.com/v1/me/tracks?limit=50',
              )
            : const <RemoteTrackItem>[];

        final playlistMap =
            <
              String,
              ({RemotePlaylistSummary summary, List<RemoteTrackItem> tracks})
            >{};
        for (final pl in playlists) {
          final tracks = await _fetchPaginatedRestTracks(
            bearer: candidateBearer,
            clientToken: aux.clientToken,
            initialUrl:
                'https://api.spotify.com/v1/playlists/${pl.id}/tracks?limit=100',
          );
          playlistMap[pl.id] = (summary: pl, tracks: tracks);
        }
        return RemoteSelectedCatalog(
          likedTracks: likedTracks,
          playlistTracks: playlistMap,
        );
      } catch (_) {
        // Fall through to native WebKit Pathfinder harvester!
      }
    }

    // 2. Native WebKit Pathfinder harvester on macOS (uses `open.spotify.com`'s
    //    own live JS bundle, TOTP, and dynamic persistedQuery hashes!).
    if (spDc != null && spDc.isNotEmpty && !kIsWeb && Platform.isMacOS) {
      final raw = await _macNativeAuthChannel.invokeMapMethod<String, dynamic>(
        'spotifyHarvestCatalog',
        {
          'spDc': spDc,
          'includeLikes': includeLikes,
          'playlistIds': [for (final p in playlists) p.id],
        },
      );
      if (raw != null) {
        final likedTracks = _parseHarvestedTrackList(raw['likedTracks']);
        final rawPlMap = raw['playlistTracks'];
        final playlistMap =
            <
              String,
              ({RemotePlaylistSummary summary, List<RemoteTrackItem> tracks})
            >{};
        for (final pl in playlists) {
          final list = rawPlMap is Map ? rawPlMap[pl.id] : null;
          playlistMap[pl.id] = (
            summary: pl,
            tracks: _parseHarvestedTrackList(list),
          );
        }
        return RemoteSelectedCatalog(
          likedTracks: likedTracks,
          playlistTracks: playlistMap,
        );
      }
    }

    throw const ValidationFailure('connectedServices.authExpired');
  }

  List<RemoteTrackItem> _parseHarvestedTrackList(Object? rawList) {
    if (rawList is! List) return const [];
    final out = <RemoteTrackItem>[];
    for (final item in rawList) {
      if (item is! Map) continue;
      final id = item['remoteId']?.toString().trim() ?? '';
      final title = item['title']?.toString().trim() ?? '';
      if (id.isEmpty || title.isEmpty) continue;
      final artists = <String>[
        if (item['artists'] is List)
          for (final a in item['artists'] as List)
            if (a != null && a.toString().trim().isNotEmpty)
              a.toString().trim(),
      ];
      final durationMs = (item['durationMs'] as num?)?.toInt() ?? 0;
      final addedStr = item['addedAt'] as String?;
      out.add(
        RemoteTrackItem(
          remoteId: id,
          title: title,
          artists: artists,
          album: (item['album'] as String?)?.trim(),
          duration: Duration(milliseconds: durationMs > 0 ? durationMs : 0),
          artworkUrl: item['artworkUrl'] as String?,
          addedAt: addedStr != null ? DateTime.tryParse(addedStr) : null,
        ),
      );
    }
    return out;
  }

  Future<List<RemoteTrackItem>> _fetchPaginatedRestTracks({
    required String bearer,
    String? clientToken,
    required String initialUrl,
  }) async {
    final headers = _buildHeaders(bearer: bearer, clientToken: clientToken);
    final result = <RemoteTrackItem>[];
    String? nextUrl = initialUrl;
    var pages = 0;
    while (nextUrl != null && pages < 80) {
      pages++;
      final res = await _dio.get<Map<String, dynamic>>(
        nextUrl,
        options: Options(headers: headers),
      );
      final page = res.data ?? const {};
      final items = page['items'];
      if (items is List) {
        for (final entry in items) {
          if (entry is! Map) continue;
          final rawTrack = entry['track'] ?? entry['item'];
          if (rawTrack is! Map || rawTrack['is_local'] == true) continue;
          final addedAtStr = entry['added_at'] as String?;
          final mapped = mapSpotifyTrack(
            Map<String, dynamic>.from(rawTrack),
            addedAt: addedAtStr != null ? DateTime.tryParse(addedAtStr) : null,
          );
          if (mapped != null) result.add(mapped);
        }
      }
      nextUrl = page['next'] as String?;
    }
    return result;
  }

  static RemoteTrackItem? mapSpotifyTrack(
    Map<String, dynamic> track, {
    DateTime? addedAt,
  }) {
    final id = track['id']?.toString();
    final title = (track['name'] as String?)?.trim();
    if (id == null || id.isEmpty || title == null || title.isEmpty) {
      return null;
    }
    final artists = <String>[];
    if (track['artists'] is List) {
      for (final a in track['artists'] as List) {
        if (a is Map && a['name'] is String) {
          final name = (a['name'] as String).trim();
          if (name.isNotEmpty) artists.add(name);
        }
      }
    }
    String? albumName;
    String? artworkUrl;
    int? year;
    final album = track['album'];
    if (album is Map) {
      albumName = (album['name'] as String?)?.trim();
      artworkUrl = _firstImageUrl(album['images']);
      final releaseDate = album['release_date'] as String?;
      if (releaseDate != null && releaseDate.length >= 4) {
        year = int.tryParse(releaseDate.substring(0, 4));
      }
    }
    final durationMs = (track['duration_ms'] as num?)?.toInt() ?? 0;

    return RemoteTrackItem(
      remoteId: id,
      title: title,
      artists: artists,
      album: albumName?.isEmpty == true ? null : albumName,
      duration: Duration(milliseconds: durationMs > 0 ? durationMs : 0),
      artworkUrl: artworkUrl,
      year: year,
      addedAt: addedAt,
    );
  }

  static String? _firstImageUrl(Object? images) {
    if (images is List && images.isNotEmpty) {
      final first = images.first;
      if (first is Map && first['url'] is String) {
        final url = (first['url'] as String).trim();
        if (url.isNotEmpty) return url;
      }
    }
    return null;
  }
}
