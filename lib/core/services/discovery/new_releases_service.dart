import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:equatable/equatable.dart';
import 'package:owlsonic/core/services/playback/catalog_query_stream_resolver.dart';
import 'package:owlsonic/layers/data/datasources/local/shared_playable/shared_playable_snapshot_store.dart';
import 'package:owlsonic/layers/domain/entities/playable_ref.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:shared_preferences/shared_preferences.dart';

class NewReleaseItem extends Equatable {
  const NewReleaseItem({
    required this.id,
    required this.title,
    required this.artistName,
    required this.artworkUrl,
    required this.releaseDate,
    this.durationMs = 0,
    this.fromYourArtist = false,
  });

  final String id;
  final String title;
  final String artistName;
  final String? artworkUrl;
  final DateTime? releaseDate;
  final int durationMs;
  final bool fromYourArtist;

  Map<String, Object?> toJson() => {
    'id': id,
    'title': title,
    'artistName': artistName,
    'artworkUrl': artworkUrl,
    'releaseDate': releaseDate?.toIso8601String(),
    'durationMs': durationMs,
    'fromYourArtist': fromYourArtist,
  };

  static NewReleaseItem? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id']?.toString().trim() ?? '';
    final title = raw['title']?.toString().trim() ?? '';
    final artistName = raw['artistName']?.toString().trim() ?? '';
    if (id.isEmpty || title.isEmpty || artistName.isEmpty) return null;
    final dateRaw = raw['releaseDate']?.toString();
    return NewReleaseItem(
      id: id,
      title: title,
      artistName: artistName,
      artworkUrl: raw['artworkUrl']?.toString(),
      releaseDate: dateRaw == null ? null : DateTime.tryParse(dateRaw),
      durationMs: (raw['durationMs'] as num?)?.toInt() ?? 0,
      fromYourArtist: raw['fromYourArtist'] == true,
    );
  }

  /// Builds a playable virtual [Track] backed by [CatalogQueryStreamResolver]
  /// so clicking any new release starts streaming immediately without saving.
  ({SharedPlayable playable, String refKey, Track track}) toPlayable() {
    final query = '$artistName - $title';
    final payload = CatalogQueryStreamResolver.encodePayload(
      trackId: '',
      query: query,
      durationMs: durationMs,
    );
    final ref = DirectProviderItemRef.of(
      CatalogQueryStreamResolver.providerName,
      payload,
    );
    final playable = SharedPlayable(
      provider: CatalogQueryStreamResolver.providerName,
      providerTrackId: payload,
      title: title,
      artists: [artistName],
      duration: durationMs > 0 ? Duration(milliseconds: durationMs) : null,
      artworkUrl: artworkUrl,
    );
    return (
      playable: playable,
      refKey: ref.storageKey,
      track: playable.toTrackForKey(ref.storageKey),
    );
  }

  @override
  List<Object?> get props => [
    id,
    title,
    artistName,
    artworkUrl,
    releaseDate,
    durationMs,
    fromYourArtist,
  ];
}

/// Fetches fresh music releases (personal top artists from the user's library
/// + fresh regional/global Apple Music RSS releases), caches them for 6 hours,
/// and prepares instant streaming tracks via [CatalogQueryStreamResolver].
class NewReleasesService {
  NewReleasesService({
    Dio? dio,
    required SharedPreferences prefs,
    required SharedPlayableSnapshotStore snapshots,
    String workspaceKey = 'default',
    DateTime Function()? now,
  }) : _dio = dio ?? Dio(),
       _prefs = prefs,
       _snapshots = snapshots,
       _workspaceKey = workspaceKey,
       _now = now ?? DateTime.now;

  static const _cacheKey = 'home.new_releases.v1';
  static const _cacheTsKey = 'home.new_releases.ts.v1';
  static const _cacheTtl = Duration(hours: 6);

  final Dio _dio;
  final SharedPreferences _prefs;
  final SharedPlayableSnapshotStore _snapshots;
  final String _workspaceKey;
  final DateTime Function() _now;

  String get _scopedCacheKey =>
      _workspaceKey == 'default' ? _cacheKey : '$_cacheKey.$_workspaceKey';
  String get _scopedCacheTsKey =>
      _workspaceKey == 'default' ? _cacheTsKey : '$_cacheTsKey.$_workspaceKey';

  List<NewReleaseItem>? _memory;
  Future<List<NewReleaseItem>>? _inFlight;

  /// Returns cached items synchronously if available so Home renders without
  /// waiting on the network.
  List<NewReleaseItem>? peekCached() {
    if (_memory != null) return _memory;
    final raw = _prefs.getString(_scopedCacheKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return null;
      final parsed = decoded
          .map(NewReleaseItem.fromJson)
          .whereType<NewReleaseItem>()
          .toList(growable: false);
      if (parsed.isEmpty) return null;
      _memory = parsed;
      return parsed;
    } catch (_) {
      return null;
    }
  }

  Future<List<NewReleaseItem>> load({
    List<String> favoriteArtists = const [],
    String country = 'ru',
    bool forceRefresh = false,
  }) {
    if (!forceRefresh) {
      final cached = peekCached();
      final ts = _prefs.getInt(_scopedCacheTsKey);
      if (cached != null &&
          cached.isNotEmpty &&
          ts != null &&
          _now().millisecondsSinceEpoch - ts < _cacheTtl.inMilliseconds) {
        return Future.value(cached);
      }
    }
    return _inFlight ??= _fetch(
      favoriteArtists: favoriteArtists,
      country: country,
    ).whenComplete(() => _inFlight = null);
  }

  Future<List<NewReleaseItem>> _fetch({
    required List<String> favoriteArtists,
    required String country,
  }) async {
    final results = <NewReleaseItem>[];
    final seen = <String>{};

    void addItem(NewReleaseItem item) {
      final key =
          '${item.artistName.toLowerCase().trim()}|${item.title.toLowerCase().trim()}';
      if (seen.add(key)) results.add(item);
    }

    // 1. Personal new releases from top artists in the user's library (last 45d).
    final cutoff = _now().subtract(const Duration(days: 45));
    final topArtists = favoriteArtists
        .map((a) => a.trim())
        .where((a) => a.length >= 2)
        .take(4)
        .toList(growable: false);
    if (topArtists.isNotEmpty) {
      final artistBatches = await Future.wait(
        topArtists.map((artist) => _fetchArtistRecent(artist, country, cutoff)),
      );
      final personal = artistBatches.expand((b) => b).toList()
        ..sort((a, b) {
          final da = a.releaseDate ?? DateTime.fromMillisecondsSinceEpoch(0);
          final db = b.releaseDate ?? DateTime.fromMillisecondsSinceEpoch(0);
          return db.compareTo(da);
        });
      for (final item in personal.take(6)) {
        addItem(item);
      }
    }

    // 2. Fresh regional chart releases from Apple Music RSS (no API key needed).
    final rssItems = List<NewReleaseItem>.of(await _fetchAppleRss(country))
      ..sort((a, b) {
        final da = a.releaseDate ?? DateTime.fromMillisecondsSinceEpoch(0);
        final db = b.releaseDate ?? DateTime.fromMillisecondsSinceEpoch(0);
        return db.compareTo(da);
      });
    for (final item in rssItems) {
      addItem(item);
      if (results.length >= 24) break;
    }

    if (results.isNotEmpty) {
      _memory = List.unmodifiable(results);
      unawaited(
        _prefs.setString(
          _scopedCacheKey,
          jsonEncode([for (final r in results) r.toJson()]),
        ),
      );
      unawaited(
        _prefs.setInt(_scopedCacheTsKey, _now().millisecondsSinceEpoch),
      );
    }
    return _memory ?? peekCached() ?? const [];
  }

  Future<List<NewReleaseItem>> _fetchAppleRss(String country) async {
    final cc = country.toLowerCase() == 'ru' ? 'ru' : 'us';
    try {
      final res = await _dio.get<dynamic>(
        'https://rss.marketingtools.apple.com/api/v2/$cc/music/most-played/50/songs.json',
        options: Options(
          sendTimeout: const Duration(seconds: 6),
          receiveTimeout: const Duration(seconds: 8),
        ),
      );
      final data = res.data is String ? jsonDecode(res.data as String) : res.data;
      if (data is! Map) return const [];
      final feed = data['feed'];
      if (feed is! Map) return const [];
      final rawResults = feed['results'];
      if (rawResults is! List) return const [];
      final out = <NewReleaseItem>[];
      for (final entry in rawResults) {
        if (entry is! Map) continue;
        final id = entry['id']?.toString().trim() ?? '';
        final title = entry['name']?.toString().trim() ?? '';
        final artist = entry['artistName']?.toString().trim() ?? '';
        if (id.isEmpty || title.isEmpty || artist.isEmpty) continue;
        final art = _upgradeAppleArtwork(entry['artworkUrl100']?.toString());
        final releaseDate = entry['releaseDate'] != null
            ? DateTime.tryParse(entry['releaseDate'].toString())
            : null;
        out.add(
          NewReleaseItem(
            id: 'apple:$id',
            title: title,
            artistName: artist,
            artworkUrl: art,
            releaseDate: releaseDate,
          ),
        );
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  Future<List<NewReleaseItem>> _fetchArtistRecent(
    String artist,
    String country,
    DateTime cutoff,
  ) async {
    final cc = country.toLowerCase() == 'ru' ? 'ru' : 'us';
    try {
      final res = await _dio.get<dynamic>(
        'https://itunes.apple.com/search',
        queryParameters: {
          'term': artist,
          'entity': 'song',
          'attribute': 'artistTerm',
          'limit': '8',
          'country': cc,
        },
        options: Options(
          sendTimeout: const Duration(seconds: 5),
          receiveTimeout: const Duration(seconds: 6),
        ),
      );
      final data = res.data is String ? jsonDecode(res.data as String) : res.data;
      if (data is! Map) return const [];
      final rawResults = data['results'];
      if (rawResults is! List) return const [];
      final needle = artist.toLowerCase();
      final out = <NewReleaseItem>[];
      for (final entry in rawResults) {
        if (entry is! Map) continue;
        final artistName = entry['artistName']?.toString().trim() ?? '';
        if (!artistName.toLowerCase().contains(needle)) continue;
        final releaseRaw = entry['releaseDate']?.toString();
        final releaseDate = releaseRaw == null
            ? null
            : DateTime.tryParse(releaseRaw);
        if (releaseDate == null || releaseDate.isBefore(cutoff)) continue;
        final id = entry['trackId']?.toString().trim() ?? '';
        final title = entry['trackName']?.toString().trim() ?? '';
        if (id.isEmpty || title.isEmpty) continue;
        out.add(
          NewReleaseItem(
            id: 'itunes:$id',
            title: title,
            artistName: artistName,
            artworkUrl: _upgradeAppleArtwork(
              entry['artworkUrl100']?.toString(),
            ),
            releaseDate: releaseDate,
            durationMs: (entry['trackTimeMillis'] as num?)?.toInt() ?? 0,
            fromYourArtist: true,
          ),
        );
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// Prepares a playable queue from [items] starting at [startIndex], saving
  /// snapshots so the player & queue UI render covers and titles cleanly.
  Future<({List<Track> queue, Track startTrack})> prepareQueue(
    List<NewReleaseItem> items,
    int startIndex,
  ) async {
    final queue = <Track>[];
    for (final item in items) {
      final built = item.toPlayable();
      await _snapshots.saveDirect(built.playable);
      queue.add(built.track);
    }
    return (queue: queue, startTrack: queue[startIndex.clamp(0, queue.length - 1)]);
  }

  static String? _upgradeAppleArtwork(String? url) {
    if (url == null || url.isEmpty) return null;
    return url.replaceAll('100x100bb', '500x500bb');
  }
}
