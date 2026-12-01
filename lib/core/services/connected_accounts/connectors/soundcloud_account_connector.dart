import 'package:dio/dio.dart';
import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/layers/data/datasources/remote/soundcloud_track_source.dart';
import 'package:owlsonic/layers/domain/entities/connected_accounts/connected_account_models.dart';

class SoundcloudAccountConnector implements ExternalMusicAccountConnector {
  SoundcloudAccountConnector({
    Dio? dio,
    required Future<String> Function() getClientId,
    SoundcloudTrackSource? soundcloudSource,
  }) : _dio =
           dio ??
           Dio(
             BaseOptions(
               connectTimeout: const Duration(seconds: 12),
               receiveTimeout: const Duration(seconds: 25),
             ),
           ),
       _getClientId = getClientId,
       _soundcloudSource = soundcloudSource;

  final Dio _dio;
  final Future<String> Function() _getClientId;
  final SoundcloudTrackSource? _soundcloudSource;

  @override
  ConnectedMusicProvider get provider => ConnectedMusicProvider.soundcloud;

  static String normalizeProfileUrl(String raw) {
    var trimmed = raw.trim();
    if (trimmed.startsWith('@')) trimmed = trimmed.substring(1).trim();
    if (trimmed.isEmpty) {
      throw const ValidationFailure('connectedServices.invalidInput');
    }
    if (!trimmed.contains('://') && !trimmed.startsWith('soundcloud.com/')) {
      return 'https://soundcloud.com/$trimmed';
    }
    if (trimmed.startsWith('soundcloud.com/')) {
      trimmed = 'https://$trimmed';
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.pathSegments.isEmpty) {
      throw const ValidationFailure('connectedServices.invalidInput');
    }
    // Strip `/likes` or `/sets` suffix if user pasted their likes URL directly.
    final handle = uri.pathSegments.first;
    return 'https://soundcloud.com/$handle';
  }

  Map<String, String> _headers(StoredServiceCredentials creds) {
    if (creds.isPublicLink) return const {};
    var token = creds.secret.trim();
    if (token.toLowerCase().startsWith('oauth ')) {
      token = token.substring(6).trim();
    }
    if (token.isEmpty) return const {};
    return {'Authorization': 'OAuth $token'};
  }

  @override
  Future<RemoteCatalogOverview> fetchOverview(
    StoredServiceCredentials creds,
  ) async {
    final clientId = await _getClientId();
    final headers = _headers(creds);

    final Map<String, dynamic> userJson;
    if (creds.isPublicLink) {
      final profileUrl = normalizeProfileUrl(creds.secret);
      final res = await _dio.get<Map<String, dynamic>>(
        'https://api-v2.soundcloud.com/resolve',
        queryParameters: {'url': profileUrl, 'client_id': clientId},
      );
      userJson = res.data ?? const {};
      if (userJson['kind'] != 'user' && userJson['id'] == null) {
        throw const ValidationFailure('connectedServices.accountNotFound');
      }
    } else {
      final res = await _dio.get<Map<String, dynamic>>(
        'https://api-v2.soundcloud.com/me',
        queryParameters: {'client_id': clientId},
        options: Options(headers: headers),
      );
      userJson = res.data ?? const {};
      if (userJson['id'] == null) {
        throw const ValidationFailure('connectedServices.authExpired');
      }
    }

    final userId = userJson['id'].toString();
    final username =
        (userJson['username'] as String?)?.trim().isNotEmpty == true
        ? (userJson['username'] as String).trim()
        : (userJson['permalink']?.toString() ?? userId);
    final handle = userJson['permalink'] as String?;
    final avatarUrl = _upgradeArtwork(userJson['avatar_url'] as String?);
    final likedCount =
        (userJson['likes_count'] as num?)?.toInt() ??
        (userJson['public_favorites_count'] as num?)?.toInt() ??
        0;

    final playlists = await _fetchUserPlaylists(
      userId: userId,
      clientId: clientId,
      headers: headers,
    );

    return RemoteCatalogOverview(
      profile: ConnectedAccountProfile(
        provider: ConnectedMusicProvider.soundcloud,
        userId: userId,
        displayName: username,
        handle: handle != null ? '@$handle' : null,
        avatarUrl: avatarUrl,
        isPublicLinkOnly: creds.isPublicLink,
      ),
      likedCount: likedCount,
      playlists: playlists,
    );
  }

  Future<List<RemotePlaylistSummary>> _fetchUserPlaylists({
    required String userId,
    required String clientId,
    required Map<String, String> headers,
  }) async {
    final result = <RemotePlaylistSummary>[];
    final seen = <String>{};
    String? nextUrl =
        'https://api-v2.soundcloud.com/users/$userId/playlists?limit=100&client_id=$clientId';
    var pages = 0;
    while (nextUrl != null && pages < 5) {
      pages++;
      final urlWithKey = nextUrl.contains('client_id=')
          ? nextUrl
          : '$nextUrl${nextUrl.contains('?') ? '&' : '?'}client_id=$clientId';
      final res = await _dio.get<Map<String, dynamic>>(
        urlWithKey,
        options: Options(headers: headers),
      );
      final data = res.data ?? const {};
      final collection = data['collection'];
      if (collection is List) {
        for (final raw in collection) {
          if (raw is! Map) continue;
          final id = raw['id']?.toString();
          final title = raw['title']?.toString().trim();
          if (id == null ||
              id.isEmpty ||
              title == null ||
              title.isEmpty ||
              !seen.add(id)) {
            continue;
          }
          final count =
              (raw['track_count'] as num?)?.toInt() ??
              (raw['tracks'] is List ? (raw['tracks'] as List).length : 0);
          String? cover = _upgradeArtwork(raw['artwork_url'] as String?);
          if (cover == null && raw['tracks'] is List) {
            for (final t in raw['tracks'] as List) {
              if (t is Map && t['artwork_url'] is String) {
                cover = _upgradeArtwork(t['artwork_url'] as String);
                if (cover != null) break;
              }
            }
          }
          result.add(
            RemotePlaylistSummary(
              id: id,
              title: title,
              trackCount: count,
              artworkUrl: cover,
              ownerId: userId,
              extraToken: raw['secret_token'] as String?,
            ),
          );
        }
      }
      nextUrl = data['next_href'] as String?;
    }
    return result;
  }

  @override
  Future<RemoteSelectedCatalog> fetchSelectedCatalog(
    StoredServiceCredentials creds, {
    required ConnectedAccountProfile profile,
    required bool includeLikes,
    required List<RemotePlaylistSummary> playlists,
  }) async {
    final clientId = await _getClientId();
    final headers = _headers(creds);

    final likedTracks = includeLikes
        ? await _fetchLikedTracks(
            userId: profile.userId,
            clientId: clientId,
            headers: headers,
          )
        : const <RemoteTrackItem>[];

    final playlistMap =
        <String, ({RemotePlaylistSummary summary, List<RemoteTrackItem> tracks})>{};
    for (final pl in playlists) {
      final tracks = await _fetchPlaylistTracks(
        playlist: pl,
        clientId: clientId,
        headers: headers,
      );
      playlistMap[pl.id] = (summary: pl, tracks: tracks);
    }

    return RemoteSelectedCatalog(
      likedTracks: likedTracks,
      playlistTracks: playlistMap,
    );
  }

  Future<List<RemoteTrackItem>> _fetchLikedTracks({
    required String userId,
    required String clientId,
    required Map<String, String> headers,
  }) async {
    final rawTracks = <Map<String, dynamic>>[];
    String? nextUrl =
        'https://api-v2.soundcloud.com/users/$userId/track_likes?limit=200&linked_partitioning=1&client_id=$clientId';
    var pages = 0;
    while (nextUrl != null && pages < 25) {
      pages++;
      final urlWithKey = nextUrl.contains('client_id=')
          ? nextUrl
          : '$nextUrl${nextUrl.contains('?') ? '&' : '?'}client_id=$clientId';
      final res = await _dio.get<Map<String, dynamic>>(
        urlWithKey,
        options: Options(headers: headers),
      );
      final data = res.data ?? const {};
      final collection = data['collection'];
      if (collection is List) {
        for (final entry in collection) {
          if (entry is Map && entry['track'] is Map) {
            final t = Map<String, dynamic>.from(entry['track'] as Map);
            if (entry['created_at'] is String) {
              t['_liked_at'] = entry['created_at'];
            }
            rawTracks.add(t);
          }
        }
      }
      nextUrl = data['next_href'] as String?;
    }
    final hydrated = await _hydrateStubs(rawTracks, clientId, headers);
    return [for (final t in hydrated) ?_mapTrack(t)];
  }

  Future<List<RemoteTrackItem>> _fetchPlaylistTracks({
    required RemotePlaylistSummary playlist,
    required String clientId,
    required Map<String, String> headers,
  }) async {
    final query = <String, dynamic>{
      'client_id': clientId,
      if (playlist.extraToken != null && playlist.extraToken!.isNotEmpty)
        'secret_token': playlist.extraToken,
    };
    final res = await _dio.get<Map<String, dynamic>>(
      'https://api-v2.soundcloud.com/playlists/${playlist.id}',
      queryParameters: query,
      options: Options(headers: headers),
    );
    final rawList = res.data?['tracks'];
    if (rawList is! List) return const [];
    final maps = [
      for (final item in rawList)
        if (item is Map) Map<String, dynamic>.from(item),
    ];
    final hydrated = await _hydrateStubs(maps, clientId, headers);
    return [for (final t in hydrated) ?_mapTrack(t)];
  }

  Future<List<Map<String, dynamic>>> _hydrateStubs(
    List<Map<String, dynamic>> items,
    String clientId,
    Map<String, String> headers,
  ) async {
    final stubIds = <String>[];
    for (final item in items) {
      if (item['title'] == null && item['id'] != null) {
        stubIds.add(item['id'].toString());
      }
    }
    final fetchedById = <String, Map<String, dynamic>>{};
    for (var i = 0; i < stubIds.length; i += 50) {
      final end = i + 50 < stubIds.length ? i + 50 : stubIds.length;
      final batch = stubIds.sublist(i, end).join(',');
      final res = await _dio.get<List<dynamic>>(
        'https://api-v2.soundcloud.com/tracks',
        queryParameters: {'ids': batch, 'client_id': clientId},
        options: Options(headers: headers),
      );
      for (final raw in res.data ?? const []) {
        if (raw is Map && raw['id'] != null) {
          final typed = Map<String, dynamic>.from(raw);
          fetchedById[raw['id'].toString()] = typed;
        }
      }
    }
    final result = <Map<String, dynamic>>[];
    for (final item in items) {
      final id = item['id']?.toString();
      final full = item['title'] != null
          ? item
          : (id != null ? fetchedById[id] : null);
      if (full != null) {
        _soundcloudSource?.rememberTrackPayload(full);
        result.add(full);
      }
    }
    return result;
  }

  RemoteTrackItem? _mapTrack(Map<String, dynamic> raw) {
    final id = raw['id']?.toString();
    final rawTitle = (raw['title'] as String?)?.trim();
    if (id == null || id.isEmpty || rawTitle == null || rawTitle.isEmpty) {
      return null;
    }
    final meta = raw['publisher_metadata'];
    String? artist = meta is Map ? (meta['artist'] as String?)?.trim() : null;
    final album = meta is Map ? (meta['album_title'] as String?)?.trim() : null;
    final user = raw['user'];
    final uploader = user is Map ? (user['username'] as String?)?.trim() : null;
    var title = rawTitle;

    if ((artist == null || artist.isEmpty) && rawTitle.contains(' - ')) {
      final parts = rawTitle.split(' - ');
      if (parts.length >= 2 && parts.first.trim().isNotEmpty) {
        artist = parts.first.trim();
        title = parts.sublist(1).join(' - ').trim();
      }
    }
    artist ??= uploader ?? '';

    final durationMs =
        (raw['full_duration'] as num?)?.toInt() ??
        (raw['duration'] as num?)?.toInt() ??
        0;
    final artwork =
        _upgradeArtwork(raw['artwork_url'] as String?) ??
        (user is Map ? _upgradeArtwork(user['avatar_url'] as String?) : null);
    final permalinkUrl = raw['permalink_url'] as String?;
    final createdAtStr =
        (raw['_liked_at'] as String?) ?? (raw['created_at'] as String?);
    final releaseDate = raw['release_date'] as String? ?? createdAtStr;
    int? year;
    if (releaseDate != null && releaseDate.length >= 4) {
      year = int.tryParse(releaseDate.substring(0, 4));
    }

    return RemoteTrackItem(
      remoteId: id,
      title: title,
      artists: artist.isEmpty ? const [] : [artist],
      album: album?.isEmpty == true ? null : album,
      duration: Duration(milliseconds: durationMs > 0 ? durationMs : 0),
      artworkUrl: artwork,
      year: year,
      directStreamUrl: permalinkUrl,
      directSoundcloudTrackId: id,
      addedAt: createdAtStr != null ? DateTime.tryParse(createdAtStr) : null,
    );
  }

  static String? _upgradeArtwork(String? url) {
    if (url == null || url.trim().isEmpty) return null;
    return url.replaceAll('-large.', '-t500x500.');
  }
}
