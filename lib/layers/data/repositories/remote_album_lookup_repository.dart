import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:owlsonic/layers/domain/entities/album_details.dart';
import 'package:owlsonic/layers/domain/entities/artist_catalog_details.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/repositories/album_lookup_repository.dart';
import 'package:owlsonic/layers/domain/repositories/lyrics_provider.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:owlsonic/layers/domain/services/lyrics_track_matcher.dart';

class _AlbumCandidateRef {
  const _AlbumCandidateRef({
    required this.provider,
    required this.albumId,
    required this.trackTitle,
    required this.artistName,
    required this.albumTitle,
    required this.score,
    this.artworkUrl,
  });

  final String provider; // 'deezer' | 'itunes'
  final String albumId;
  final String trackTitle;
  final String artistName;
  final String albumTitle;
  final double score;
  final String? artworkUrl;
}

class RemoteAlbumLookupRepository implements AlbumLookupRepository {
  RemoteAlbumLookupRepository({
    required TrackRepository tracks,
    Dio? dio,
    LyricsTrackMatcher matcher = const LyricsTrackMatcher(),
    this.timeout = const Duration(seconds: 10),
  }) : _tracks = tracks,
       _matcher = matcher,
       _dio =
           dio ??
           Dio(
             BaseOptions(
               connectTimeout: timeout,
               receiveTimeout: timeout,
               sendTimeout: timeout,
             ),
           );

  final TrackRepository _tracks;
  final LyricsTrackMatcher _matcher;
  final Dio _dio;
  final Duration timeout;

  final Map<String, AlbumDetails> _cache = {};

  static final RegExp _tributeOrKaraokeNoise = RegExp(
    r'\b(?:karaoke|tribute|lullaby|8-bit|8\s*bit|string\s+quartet|originally\s+performed|piano\s+version|made\s+famous\s+by|cover\s+version)\b',
    caseSensitive: false,
  );

  @override
  Future<AlbumDetails?> resolveForTrack(Track seedTrack) async {
    final search = _matcher.buildSearchCandidate(
      LyricsRequest(
        trackId: seedTrack.id,
        title: seedTrack.title,
        artists: seedTrack.artists.map((a) => a.name).toList(),
        album: seedTrack.album,
        duration: seedTrack.duration == Duration.zero
            ? null
            : seedTrack.duration,
      ),
    );
    final cacheKey =
        'v2:${search.artist.toLowerCase()}|${search.title.toLowerCase()}|${seedTrack.duration.inSeconds}|${(seedTrack.album ?? '').toLowerCase()}';

    AlbumDetails? rawAlbum = _cache[cacheKey];
    if (rawAlbum == null) {
      rawAlbum = await _resolveBestVerifiedAlbum(seedTrack, search);
      rawAlbum ??= await _resolveFromLocalLibrary(seedTrack, search);
      if (rawAlbum != null) {
        if (_cache.length >= 96) {
          _cache.remove(_cache.keys.first);
        }
        _cache[cacheKey] = rawAlbum;
      }
    }

    if (rawAlbum == null) return null;
    return _attachLocalLibraryTracks(rawAlbum, seedTrack);
  }

  @override
  Future<AlbumDetails?> resolveBySummary(ArtistAlbumSummary summary) async {
    final cacheKey = 'summary:${summary.id}';
    AlbumDetails? rawAlbum = _cache[cacheKey];
    if (rawAlbum == null) {
      if (summary.id.startsWith('itunes:')) {
        final cid = int.tryParse(summary.id.substring('itunes:'.length));
        if (cid != null) {
          rawAlbum = await _lookupItunesCollectionById(
            cid,
            fallbackTitle: summary.title,
            fallbackArtist: summary.artist,
            fallbackArt: summary.artworkUrl,
          );
        }
      } else if (summary.id.startsWith('deezer:')) {
        final albumId = summary.id.substring('deezer:'.length);
        if (albumId.isNotEmpty) {
          rawAlbum = await _lookupDeezerAlbumById(
            albumId,
            fallbackTitle: summary.title,
            fallbackArtist: summary.artist,
            fallbackArt: summary.artworkUrl,
          );
        }
      }
      if (rawAlbum != null) {
        if (_cache.length >= 96) {
          _cache.remove(_cache.keys.first);
        }
        _cache[cacheKey] = rawAlbum;
      }
    }
    if (rawAlbum == null) return null;
    return _attachLocalLibraryTracks(rawAlbum, null);
  }

  /// Queries Deezer and iTunes (US + RU) in parallel, strictly filters out
  /// tribute/karaoke/wrong-artist hits, ranks candidates by exact title + exact
  /// artist + duration match, and verifies the resulting tracklist contains the
  /// seed song.
  Future<AlbumDetails?> _resolveBestVerifiedAlbum(
    Track seedTrack,
    LyricsSearchCandidate search,
  ) async {
    if (search.title.isEmpty) return null;

    final allowedArtists = _buildAllowedArtists(seedTrack, search);
    final results = await Future.wait([
      _searchDeezerCandidates(seedTrack, search, allowedArtists),
      _searchItunesCandidates(seedTrack, search, allowedArtists, country: 'US'),
      _searchItunesCandidates(seedTrack, search, allowedArtists, country: 'RU'),
    ]);

    final candidates = <_AlbumCandidateRef>[
      ...results[0],
      ...results[1],
      ...results[2],
    ]..sort((a, b) => b.score.compareTo(a.score));

    // Deduplicate by `provider:albumId`.
    final seen = <String>{};
    final ordered = <_AlbumCandidateRef>[];
    for (final c in candidates) {
      final key = '${c.provider}:${c.albumId}';
      if (seen.add(key)) ordered.add(c);
    }

    final targetTitle = _norm(_matcher.stripBenignTitleNoise(search.title));
    for (final cand in ordered.take(4)) {
      final details = cand.provider == 'deezer'
          ? await _lookupDeezerAlbumById(
              cand.albumId,
              fallbackTitle: cand.albumTitle,
              fallbackArtist: cand.artistName,
              fallbackArt: cand.artworkUrl ?? seedTrack.imageUrl,
              seedTrackId: seedTrack.id,
            )
          : await _lookupItunesCollectionById(
              int.parse(cand.albumId),
              fallbackTitle: cand.albumTitle,
              fallbackArtist: cand.artistName,
              fallbackArt: cand.artworkUrl ?? seedTrack.imageUrl,
              seedTrackId: seedTrack.id,
            );
      if (details == null || details.tracks.isEmpty) continue;

      // Verify the fetched album tracklist genuinely contains our seed track!
      final containsSeed = details.tracks.any(
        (t) => _norm(_matcher.stripBenignTitleNoise(t.title)) == targetTitle,
      );
      if (containsSeed) {
        return details;
      }
    }
    return null;
  }

  Set<String> _buildAllowedArtists(
    Track seedTrack,
    LyricsSearchCandidate search,
  ) {
    final set = <String>{};
    void addRaw(String value) {
      final cleaned = LyricsTrackMatcher.cleanArtistName(value);
      final n = _norm(cleaned);
      if (n.isNotEmpty && n != 'unknown' && n != 'unknown artist') {
        set.add(n);
      }
      for (final part in cleaned.split(
        RegExp(
          r'\s*(?:,|&|\bx\b|\bfeat\.?|\bft\.?|\bfeaturing|\bwith)\s*',
          caseSensitive: false,
        ),
      )) {
        final pn = _norm(LyricsTrackMatcher.cleanArtistName(part));
        if (pn.length >= 2) set.add(pn);
      }
    }

    addRaw(search.artist);
    for (final a in seedTrack.artists) {
      addRaw(a.name);
    }
    if (set.contains('blonded')) set.add('frank ocean');
    if (set.contains('frank ocean')) set.add('blonded');
    if (set.contains('kanye west') || set.contains('ye')) {
      set.addAll(['kanye west', 'ye']);
    }
    return set;
  }

  double? _scoreCatalogTrack({
    required String hitTitleRaw,
    required String hitArtistRaw,
    required String hitAlbumRaw,
    required int hitDurationMs,
    required int trackCount,
    required Track seedTrack,
    required LyricsSearchCandidate search,
    required Set<String> allowedArtists,
  }) {
    final seedHasTribute = _tributeOrKaraokeNoise.hasMatch(seedTrack.title);
    if (!seedHasTribute &&
        (_tributeOrKaraokeNoise.hasMatch(hitTitleRaw) ||
            _tributeOrKaraokeNoise.hasMatch(hitArtistRaw) ||
            _tributeOrKaraokeNoise.hasMatch(hitAlbumRaw))) {
      return null;
    }

    final targetTitle = _norm(_matcher.stripBenignTitleNoise(search.title));
    final hitTitle = _norm(_matcher.stripBenignTitleNoise(hitTitleRaw));
    if (targetTitle.isEmpty || hitTitle != targetTitle) {
      return null;
    }

    // Strict artist verification: candidate artist MUST match at least one
    // canonical artist token of the seed track!
    if (allowedArtists.isNotEmpty) {
      final hitArtistNorm = _norm(
        LyricsTrackMatcher.cleanArtistName(hitArtistRaw),
      );
      if (hitArtistNorm.isEmpty || hitArtistNorm == 'various artists') {
        return null;
      }
      final hitTokens = <String>{
        hitArtistNorm,
        for (final part in hitArtistRaw.split(
          RegExp(
            r'\s*(?:,|&|\bx\b|\bfeat\.?|\bft\.?|\bfeaturing|\bwith)\s*',
            caseSensitive: false,
          ),
        ))
          _norm(LyricsTrackMatcher.cleanArtistName(part)),
      }..removeWhere((s) => s.isEmpty);

      final artistMatched = allowedArtists.any(
        (allowed) => hitTokens.contains(allowed),
      );
      if (!artistMatched) return null;
    }

    // Duration check: reject wildly different recordings (>12s off).
    final seedMs = seedTrack.duration.inMilliseconds;
    var durationBonus = 0.0;
    if (seedMs > 0 && hitDurationMs > 0) {
      final delta = (seedMs - hitDurationMs).abs();
      if (delta > 12000) return null;
      durationBonus = (1.0 - delta / 12000.0) * 0.25;
    }

    var score = 1.0 + durationBonus;

    final seedAlbumNorm = _norm(seedTrack.album ?? '');
    final hitAlbumNorm = _norm(hitAlbumRaw);
    if (seedAlbumNorm.isNotEmpty && seedAlbumNorm == hitAlbumNorm) {
      score += 0.35;
    }

    // Prefer original studio album over 1-track single or compilation/deluxe
    // reissue when both contain the exact same recording!
    if (trackCount > 1) {
      score += 0.12;
    }
    if (RegExp(
      r'\b(?:greatest\s+hits|best\s+of|compilation|anthology|workout|hits\s+20\d{2})\b',
      caseSensitive: false,
    ).hasMatch(hitAlbumRaw)) {
      score -= 0.30;
    }
    if (RegExp(r'\bdeluxe\b', caseSensitive: false).hasMatch(hitAlbumRaw) &&
        !RegExp(
          r'\bdeluxe\b',
          caseSensitive: false,
        ).hasMatch(seedTrack.album ?? '')) {
      score -= 0.03;
    }

    return score;
  }

  Future<List<_AlbumCandidateRef>> _searchDeezerCandidates(
    Track seedTrack,
    LyricsSearchCandidate search,
    Set<String> allowedArtists,
  ) async {
    final cleanTitleQuery = _matcher
        .stripBenignTitleNoise(search.title)
        .replaceAll('+', ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final queries = <String>[
      if (search.artist.isNotEmpty)
        'artist:"${search.artist}" track:"$cleanTitleQuery"',
      if (search.artist.isNotEmpty)
        '${search.artist} $cleanTitleQuery'
      else
        cleanTitleQuery,
    ];

    final out = <_AlbumCandidateRef>[];
    for (final q in queries) {
      try {
        final resp = await _dio.get<dynamic>(
          'https://api.deezer.com/search',
          queryParameters: {'q': q, 'limit': 10},
          options: Options(
            responseType: ResponseType.json,
            validateStatus: (s) => s != null && s >= 200 && s < 300,
          ),
        );
        final data = resp.data;
        if (data is! Map || data['data'] is! List) continue;
        for (final raw in (data['data'] as List).whereType<Map>()) {
          final albumMap = raw['album'];
          final artistMap = raw['artist'];
          if (albumMap is! Map || albumMap['id'] == null) continue;
          final hitTitle = (raw['title'] as String? ?? '').trim();
          final hitArtist = artistMap is Map
              ? (artistMap['name'] as String? ?? '').trim()
              : '';
          final hitAlbum = (albumMap['title'] as String? ?? '').trim();
          final durSec = (raw['duration'] as num?)?.toInt() ?? 0;
          final score = _scoreCatalogTrack(
            hitTitleRaw: hitTitle,
            hitArtistRaw: hitArtist,
            hitAlbumRaw: hitAlbum,
            hitDurationMs: durSec * 1000,
            trackCount: 2,
            seedTrack: seedTrack,
            search: search,
            allowedArtists: allowedArtists,
          );
          if (score == null) continue;
          out.add(
            _AlbumCandidateRef(
              provider: 'deezer',
              albumId: albumMap['id'].toString(),
              trackTitle: hitTitle,
              artistName: hitArtist,
              albumTitle: hitAlbum,
              artworkUrl:
                  (albumMap['cover_xl'] as String?) ??
                  (albumMap['cover_big'] as String?),
              score: score,
            ),
          );
        }
        if (out.isNotEmpty) break;
      } catch (_) {
        continue;
      }
    }
    return out;
  }

  Future<List<_AlbumCandidateRef>> _searchItunesCandidates(
    Track seedTrack,
    LyricsSearchCandidate search,
    Set<String> allowedArtists, {
    required String country,
  }) async {
    final cleanTitle = _matcher
        .stripBenignTitleNoise(search.title)
        .replaceAll('+', ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final term = search.artist.isNotEmpty
        ? '${search.artist} $cleanTitle'
        : cleanTitle;
    try {
      final resp = await _dio.get<dynamic>(
        'https://itunes.apple.com/search',
        queryParameters: {
          'term': term,
          'entity': 'song',
          'country': country,
          'limit': 12,
        },
        options: Options(
          responseType: ResponseType.plain,
          validateStatus: (s) => s != null && s >= 200 && s < 300,
        ),
      );
      final map = _decodeMap(resp.data);
      final results = map['results'];
      if (results is! List || results.isEmpty) return const [];

      final out = <_AlbumCandidateRef>[];
      for (final raw in results.whereType<Map>()) {
        final cid = (raw['collectionId'] as num?)?.toInt();
        if (cid == null) continue;
        final hitTitle = (raw['trackName'] as String? ?? '').trim();
        final hitArtist = (raw['artistName'] as String? ?? '').trim();
        final hitAlbum = (raw['collectionName'] as String? ?? '').trim();
        final hitMs = (raw['trackTimeMillis'] as num?)?.toInt() ?? 0;
        final trackCount = (raw['trackCount'] as num?)?.toInt() ?? 1;
        final score = _scoreCatalogTrack(
          hitTitleRaw: hitTitle,
          hitArtistRaw: hitArtist,
          hitAlbumRaw: hitAlbum,
          hitDurationMs: hitMs,
          trackCount: trackCount,
          seedTrack: seedTrack,
          search: search,
          allowedArtists: allowedArtists,
        );
        if (score == null) continue;
        out.add(
          _AlbumCandidateRef(
            provider: 'itunes',
            albumId: '$cid',
            trackTitle: hitTitle,
            artistName: hitArtist,
            albumTitle: hitAlbum,
            artworkUrl: (raw['artworkUrl100'] as String?)?.replaceAll(
              '100x100bb',
              '600x600bb',
            ),
            score: score,
          ),
        );
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  Future<AlbumDetails?> _lookupItunesCollectionById(
    int collectionId, {
    required String fallbackTitle,
    required String fallbackArtist,
    String? fallbackArt,
    String? seedTrackId,
  }) async {
    for (final country in const ['US', 'RU']) {
      try {
        final lookupResp = await _dio.get<dynamic>(
          'https://itunes.apple.com/lookup',
          queryParameters: {
            'id': collectionId,
            'entity': 'song',
            'country': country,
            'limit': 200,
          },
          options: Options(
            responseType: ResponseType.plain,
            validateStatus: (s) => s != null && s >= 200 && s < 300,
          ),
        );
        final lookupMap = _decodeMap(lookupResp.data);
        final results = lookupMap['results'];
        if (results is! List || results.isEmpty) continue;

        Map<dynamic, dynamic>? collectionMap;
        final trackItems = <AlbumTrackItem>[];
        for (final raw in results.whereType<Map>()) {
          final wrapper = raw['wrapperType'] as String?;
          if (wrapper == 'collection') {
            collectionMap = raw;
            continue;
          }
          if (wrapper == 'track' && raw['kind'] == 'song') {
            final trackId = raw['trackId']?.toString() ?? '';
            final title = (raw['trackName'] as String? ?? '').trim();
            if (title.isEmpty) continue;
            final artist = (raw['artistName'] as String? ?? '').trim();
            final trackNo =
                (raw['trackNumber'] as num?)?.toInt() ??
                (trackItems.length + 1);
            final discNo = (raw['discNumber'] as num?)?.toInt() ?? 1;
            final durationMs = (raw['trackTimeMillis'] as num?)?.toInt() ?? 0;
            trackItems.add(
              AlbumTrackItem(
                id: 'itunes:$trackId',
                trackNumber: trackNo,
                discNumber: discNo,
                title: title,
                artist: artist,
                duration: Duration(milliseconds: durationMs),
              ),
            );
          }
        }
        if (trackItems.isEmpty) continue;

        trackItems.sort((a, b) {
          final byDisc = a.discNumber.compareTo(b.discNumber);
          if (byDisc != 0) return byDisc;
          return a.trackNumber.compareTo(b.trackNumber);
        });

        final albumTitle =
            (collectionMap?['collectionName'] as String?)?.trim() ??
            fallbackTitle;
        final albumArtist =
            (collectionMap?['artistName'] as String?)?.trim() ??
            (fallbackArtist.isNotEmpty
                ? fallbackArtist
                : trackItems.first.artist);
        final rawArt = collectionMap?['artworkUrl100'] as String?;
        final artworkUrl =
            rawArt?.replaceAll('100x100bb', '600x600bb') ?? fallbackArt;
        final releaseDate = collectionMap?['releaseDate'] as String?;
        final year = releaseDate != null && releaseDate.length >= 4
            ? int.tryParse(releaseDate.substring(0, 4))
            : null;

        return AlbumDetails(
          id: 'itunes:$collectionId',
          title: albumTitle,
          artist: albumArtist,
          artworkUrl: artworkUrl,
          releaseYear: year,
          tracks: trackItems,
          seedTrackId: seedTrackId,
        );
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  Future<AlbumDetails?> _lookupDeezerAlbumById(
    String albumId, {
    required String fallbackTitle,
    required String fallbackArtist,
    String? fallbackArt,
    String? seedTrackId,
  }) async {
    try {
      final albumResp = await _dio.get<dynamic>(
        'https://api.deezer.com/album/$albumId',
        options: Options(
          responseType: ResponseType.json,
          validateStatus: (s) => s != null && s >= 200 && s < 300,
        ),
      );
      final albumMap = albumResp.data;
      if (albumMap is! Map) return null;
      final tracksWrapper = albumMap['tracks'];
      final rawList = tracksWrapper is Map ? tracksWrapper['data'] : null;
      if (rawList is! List || rawList.isEmpty) return null;

      final items = <AlbumTrackItem>[];
      var index = 1;
      for (final raw in rawList.whereType<Map>()) {
        final id = raw['id']?.toString() ?? '$index';
        final title = (raw['title'] as String? ?? '').trim();
        if (title.isEmpty) continue;
        final artistMap = raw['artist'];
        final artist = artistMap is Map
            ? (artistMap['name'] as String? ?? '').trim()
            : fallbackArtist;
        final durSec = (raw['duration'] as num?)?.toInt() ?? 0;
        items.add(
          AlbumTrackItem(
            id: 'deezer:$id',
            trackNumber: index++,
            title: title,
            artist: artist,
            duration: Duration(seconds: durSec),
          ),
        );
      }
      if (items.isEmpty) return null;

      final albumArtistMap = albumMap['artist'];
      final albumArtist = albumArtistMap is Map
          ? (albumArtistMap['name'] as String? ?? '').trim()
          : (fallbackArtist.isNotEmpty ? fallbackArtist : items.first.artist);
      final releaseDate = albumMap['release_date'] as String?;
      final year = releaseDate != null && releaseDate.length >= 4
          ? int.tryParse(releaseDate.substring(0, 4))
          : null;

      return AlbumDetails(
        id: 'deezer:$albumId',
        title: (albumMap['title'] as String? ?? fallbackTitle).trim(),
        artist: albumArtist,
        artworkUrl:
            (albumMap['cover_xl'] as String?) ??
            (albumMap['cover_big'] as String?) ??
            fallbackArt,
        releaseYear: year,
        tracks: items,
        seedTrackId: seedTrackId,
      );
    } catch (_) {
      return null;
    }
  }

  Future<AlbumDetails?> _resolveFromLocalLibrary(
    Track seedTrack,
    LyricsSearchCandidate search,
  ) async {
    final albumName = seedTrack.album?.trim();
    if (albumName != null && albumName.isNotEmpty) {
      final all = await _tracks.getTracks();
      final matching = all
          .where((t) => _norm(t.album ?? '') == _norm(albumName))
          .toList();
      if (matching.isNotEmpty) {
        return AlbumDetails(
          id: 'local:${_norm(albumName)}',
          title: albumName,
          artist: search.artist.isNotEmpty
              ? search.artist
              : seedTrack.artists.map((a) => a.name).join(', '),
          artworkUrl: seedTrack.imageUrl,
          seedTrackId: seedTrack.id,
          tracks: [
            for (var i = 0; i < matching.length; i++)
              AlbumTrackItem(
                id: 'local:${matching[i].id}',
                trackNumber: i + 1,
                title: matching[i].title,
                artist: matching[i].artists.map((a) => a.name).join(', '),
                duration: matching[i].duration,
                localTrack: matching[i],
              ),
          ],
        );
      }
    }

    // Fallback for standalone SoundCloud/YouTube uploads not present in any
    // streaming catalog: show the track itself as its own Single release
    // instead of ever jumping to a wrong artist's album!
    return AlbumDetails(
      id: 'single:${seedTrack.id}',
      title: search.title.isNotEmpty ? search.title : seedTrack.title,
      artist: search.artist.isNotEmpty
          ? search.artist
          : seedTrack.artists.map((a) => a.name).join(', '),
      artworkUrl: seedTrack.imageUrl,
      seedTrackId: seedTrack.id,
      tracks: [
        AlbumTrackItem(
          id: 'local:${seedTrack.id}',
          trackNumber: 1,
          title: search.title.isNotEmpty ? search.title : seedTrack.title,
          artist: search.artist.isNotEmpty
              ? search.artist
              : seedTrack.artists.map((a) => a.name).join(', '),
          duration: seedTrack.duration,
          localTrack: seedTrack,
        ),
      ],
    );
  }

  Future<AlbumDetails> _attachLocalLibraryTracks(
    AlbumDetails album,
    Track? seedTrack,
  ) async {
    final libraryTracks = await _tracks.getTracks();
    final updated = <AlbumTrackItem>[];
    for (final item in album.tracks) {
      final matched = _matchInLibrary(item, libraryTracks, seedTrack);
      updated.add(matched == null ? item : item.copyWith(localTrack: matched));
    }
    return AlbumDetails(
      id: album.id,
      title: album.title,
      artist: album.artist,
      artworkUrl: album.artworkUrl,
      releaseYear: album.releaseYear,
      tracks: updated,
      seedTrackId: seedTrack?.id ?? album.seedTrackId,
    );
  }

  Track? _matchInLibrary(
    AlbumTrackItem item,
    List<Track> libraryTracks,
    Track? seedTrack,
  ) {
    final targetTitle = _norm(_matcher.stripBenignTitleNoise(item.title));
    if (targetTitle.isEmpty) return null;
    final targetArtist = _norm(item.artist);

    if (seedTrack != null) {
      final seedSearch = _matcher.buildSearchCandidate(
        LyricsRequest(
          trackId: seedTrack.id,
          title: seedTrack.title,
          artists: seedTrack.artists.map((a) => a.name).toList(),
        ),
      );
      if (_norm(_matcher.stripBenignTitleNoise(seedSearch.title)) ==
          targetTitle) {
        return seedTrack;
      }
    }

    for (final lib in libraryTracks) {
      final libSearch = _matcher.buildSearchCandidate(
        LyricsRequest(
          trackId: lib.id,
          title: lib.title,
          artists: lib.artists.map((a) => a.name).toList(),
        ),
      );
      final libTitle = _norm(_matcher.stripBenignTitleNoise(libSearch.title));
      if (libTitle != targetTitle) continue;
      final libArtist = _norm(libSearch.artist);
      if (targetArtist.isEmpty ||
          libArtist.isEmpty ||
          libArtist == targetArtist ||
          libArtist.contains(targetArtist) ||
          targetArtist.contains(libArtist)) {
        return lib;
      }
    }
    return null;
  }

  static Map<String, dynamic> _decodeMap(dynamic raw) {
    final decoded = raw is String ? jsonDecode(raw) : raw;
    if (decoded is! Map) throw const FormatException('Expected JSON object');
    return decoded.map((k, v) => MapEntry(k.toString(), v));
  }

  static String _norm(String value) => value
      .toLowerCase()
      .replaceAll('ё', 'е')
      .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}
