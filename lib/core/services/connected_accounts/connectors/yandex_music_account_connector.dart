import 'package:dio/dio.dart';
import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/layers/domain/entities/connected_accounts/connected_account_models.dart';

class YandexMusicAccountConnector implements ExternalMusicAccountConnector {
  YandexMusicAccountConnector({Dio? dio})
    : _dio =
          dio ??
          Dio(
            BaseOptions(
              baseUrl: 'https://api.music.yandex.net',
              connectTimeout: const Duration(seconds: 12),
              receiveTimeout: const Duration(seconds: 25),
            ),
          );

  final Dio _dio;

  /// Official Yandex Music mobile client OAuth app ID supporting standard
  /// Yandex login, 2FA, QR code, and Yandex Key inside WebView.
  static const oauthAuthorizeUrl =
      'https://oauth.yandex.ru/authorize?response_type=token&client_id=23cabbbdc6cd418abb4b39c32c41195d';

  @override
  ConnectedMusicProvider get provider => ConnectedMusicProvider.yandexMusic;

  Options _authOptions(String rawToken, {String? contentType}) {
    var token = rawToken.trim();
    if (token.toLowerCase().startsWith('oauth ')) {
      token = token.substring(6).trim();
    }
    return Options(
      contentType: contentType,
      headers: {
        'Authorization': 'OAuth $token',
        'X-Yandex-Music-Client': 'WindowsPhone/3.20',
        'Accept': 'application/json',
      },
    );
  }

  @override
  Future<RemoteCatalogOverview> fetchOverview(
    StoredServiceCredentials creds,
  ) async {
    final opts = _authOptions(creds.secret);
    final statusRes = await _dio.get<Map<String, dynamic>>(
      '/account/status',
      options: opts,
    );
    final result = statusRes.data?['result'];
    final account = result is Map ? result['account'] : null;
    if (account is! Map || account['uid'] == null) {
      throw const ValidationFailure('connectedServices.authExpired');
    }

    final uid = account['uid'].toString();
    final login = (account['login'] as String?)?.trim();
    final displayName =
        (account['displayName'] as String?)?.trim().isNotEmpty == true
        ? (account['displayName'] as String).trim()
        : ((account['fullName'] as String?)?.trim().isNotEmpty == true
              ? (account['fullName'] as String).trim()
              : (login ?? uid));

    // Fetch liked track refs count in one lightweight request.
    int likedCount = 0;
    try {
      final likesRes = await _dio.get<Map<String, dynamic>>(
        '/users/$uid/likes/tracks',
        options: opts,
      );
      final lib = likesRes.data?['result'];
      final tracks = lib is Map ? lib['library'] : null;
      final list = tracks is Map ? tracks['tracks'] : null;
      if (list is List) likedCount = list.length;
    } catch (_) {}

    final playlists = <RemotePlaylistSummary>[];
    try {
      final plRes = await _dio.get<Map<String, dynamic>>(
        '/users/$uid/playlists/list',
        options: opts,
      );
      final rawList = plRes.data?['result'];
      if (rawList is List) {
        for (final raw in rawList) {
          if (raw is! Map) continue;
          final kind = raw['kind']?.toString();
          final title = (raw['title'] as String?)?.trim();
          if (kind == null || kind.isEmpty || title == null || title.isEmpty) {
            continue;
          }
          final ownerUid = raw['uid']?.toString() ?? uid;
          final count = (raw['trackCount'] as num?)?.toInt() ?? 0;
          playlists.add(
            RemotePlaylistSummary(
              id: kind,
              title: title,
              trackCount: count,
              artworkUrl: _extractCover(raw),
              ownerId: ownerUid,
            ),
          );
        }
      }
    } catch (_) {}

    return RemoteCatalogOverview(
      profile: ConnectedAccountProfile(
        provider: ConnectedMusicProvider.yandexMusic,
        userId: uid,
        displayName: displayName,
        handle: login != null && login.isNotEmpty ? login : null,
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
    final likedTracks = includeLikes
        ? await _fetchLikedTracks(creds.secret, profile.userId)
        : const <RemoteTrackItem>[];

    final playlistMap =
        <String, ({RemotePlaylistSummary summary, List<RemoteTrackItem> tracks})>{};
    for (final pl in playlists) {
      final tracks = await _fetchPlaylistTracks(
        creds.secret,
        ownerUid: pl.ownerId ?? profile.userId,
        kind: pl.id,
      );
      playlistMap[pl.id] = (summary: pl, tracks: tracks);
    }

    return RemoteSelectedCatalog(
      likedTracks: likedTracks,
      playlistTracks: playlistMap,
    );
  }

  Future<List<RemoteTrackItem>> _fetchLikedTracks(
    String secret,
    String uid,
  ) async {
    final res = await _dio.get<Map<String, dynamic>>(
      '/users/$uid/likes/tracks',
      options: _authOptions(secret),
    );
    final result = res.data?['result'];
    final library = result is Map ? result['library'] : null;
    final rawRefs = library is Map ? library['tracks'] : null;
    if (rawRefs is! List || rawRefs.isEmpty) return const [];

    final orderedIds = <String>[];
    final timestamps = <String, DateTime>{};
    for (final item in rawRefs) {
      if (item is! Map || item['id'] == null) continue;
      final id = item['id'].toString();
      final albumId = item['albumId']?.toString();
      final compound = albumId != null && albumId.isNotEmpty
          ? '$id:$albumId'
          : id;
      orderedIds.add(compound);
      final ts = item['timestamp'] as String?;
      if (ts != null) {
        final parsed = DateTime.tryParse(ts);
        if (parsed != null) timestamps[id] = parsed;
      }
    }
    return _hydrateTrackIds(secret, orderedIds, timestamps: timestamps);
  }

  Future<List<RemoteTrackItem>> _fetchPlaylistTracks(
    String secret, {
    required String ownerUid,
    required String kind,
  }) async {
    final res = await _dio.get<Map<String, dynamic>>(
      '/users/$ownerUid/playlists/$kind',
      options: _authOptions(secret),
    );
    final result = res.data?['result'];
    if (result is! Map) return const [];
    final rawTracks = result['tracks'];
    if (rawTracks is! List || rawTracks.isEmpty) return const [];

    final directMapped = <RemoteTrackItem>[];
    final stubIds = <String>[];
    for (final slot in rawTracks) {
      if (slot is! Map) continue;
      final embedded = slot['track'];
      if (embedded is Map && embedded['title'] != null) {
        final mapped = mapYandexTrack(
          Map<String, dynamic>.from(embedded),
          addedAt: slot['timestamp'] is String
              ? DateTime.tryParse(slot['timestamp'] as String)
              : null,
        );
        if (mapped != null) directMapped.add(mapped);
      } else if (slot['id'] != null) {
        final id = slot['id'].toString();
        final albumId = slot['albumId']?.toString();
        stubIds.add(
          albumId != null && albumId.isNotEmpty ? '$id:$albumId' : id,
        );
      }
    }
    if (stubIds.isNotEmpty) {
      directMapped.addAll(await _hydrateTrackIds(secret, stubIds));
    }
    return directMapped;
  }

  Future<List<RemoteTrackItem>> _hydrateTrackIds(
    String secret,
    List<String> trackIds, {
    Map<String, DateTime> timestamps = const {},
  }) async {
    final items = <RemoteTrackItem>[];
    const batchSize = 250;
    for (var i = 0; i < trackIds.length; i += batchSize) {
      final end = i + batchSize < trackIds.length
          ? i + batchSize
          : trackIds.length;
      final chunk = trackIds.sublist(i, end);
      final res = await _dio.post<Map<String, dynamic>>(
        '/tracks',
        data: {
          'track-ids': chunk.join(','),
          'with-positions': 'false',
        },
        options: _authOptions(
          secret,
          contentType: Headers.formUrlEncodedContentType,
        ),
      );
      final list = res.data?['result'];
      if (list is List) {
        for (final raw in list) {
          if (raw is! Map) continue;
          final plainId = raw['id']?.toString();
          final mapped = mapYandexTrack(
            Map<String, dynamic>.from(raw),
            addedAt: plainId != null ? timestamps[plainId] : null,
          );
          if (mapped != null) items.add(mapped);
        }
      }
    }
    return items;
  }

  static RemoteTrackItem? mapYandexTrack(
    Map<String, dynamic> raw, {
    DateTime? addedAt,
  }) {
    final id = raw['id']?.toString();
    final baseTitle = (raw['title'] as String?)?.trim();
    if (id == null || id.isEmpty || baseTitle == null || baseTitle.isEmpty) {
      return null;
    }
    final version = (raw['version'] as String?)?.trim();
    final title = version != null && version.isNotEmpty
        ? '$baseTitle ($version)'
        : baseTitle;

    final artists = <String>[];
    if (raw['artists'] is List) {
      for (final a in raw['artists'] as List) {
        if (a is Map && a['name'] is String) {
          final name = (a['name'] as String).trim();
          if (name.isNotEmpty) artists.add(name);
        }
      }
    }

    String? albumTitle;
    int? year;
    String? albumId;
    if (raw['albums'] is List && (raw['albums'] as List).isNotEmpty) {
      final first = (raw['albums'] as List).first;
      if (first is Map) {
        albumTitle = (first['title'] as String?)?.trim();
        year = (first['year'] as num?)?.toInt();
        albumId = first['id']?.toString();
      }
    }

    final durationMs = (raw['durationMs'] as num?)?.toInt() ?? 0;
    final coverUri =
        (raw['coverUri'] as String?) ?? (raw['ogImage'] as String?);

    return RemoteTrackItem(
      remoteId: albumId != null && albumId.isNotEmpty ? '$id:$albumId' : id,
      title: title,
      artists: artists,
      album: albumTitle?.isEmpty == true ? null : albumTitle,
      duration: Duration(milliseconds: durationMs > 0 ? durationMs : 0),
      artworkUrl: _normalizeUriTemplate(coverUri),
      year: year,
      addedAt: addedAt,
    );
  }

  static String? _extractCover(Map<dynamic, dynamic> playlistJson) {
    final og = playlistJson['ogImage'] as String?;
    if (og != null && og.isNotEmpty) return _normalizeUriTemplate(og);
    final cover = playlistJson['cover'];
    if (cover is Map) {
      final uri = cover['uri'] as String?;
      if (uri != null && uri.isNotEmpty) return _normalizeUriTemplate(uri);
      if (cover['itemsUri'] is List && (cover['itemsUri'] as List).isNotEmpty) {
        final first = (cover['itemsUri'] as List).first;
        if (first is String) return _normalizeUriTemplate(first);
      }
    }
    return null;
  }

  static String? _normalizeUriTemplate(String? template) {
    if (template == null || template.trim().isEmpty) return null;
    var url = template.trim().replaceAll('%%', '400x400');
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      url = 'https://$url';
    }
    return url;
  }
}
