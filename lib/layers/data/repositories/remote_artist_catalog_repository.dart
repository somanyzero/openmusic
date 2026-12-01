import 'dart:convert';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:owlsonic/layers/domain/entities/album_details.dart';
import 'package:owlsonic/layers/domain/entities/artist_catalog_details.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/repositories/artist_catalog_repository.dart';
import 'package:owlsonic/layers/domain/repositories/lyrics_provider.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:owlsonic/layers/domain/services/lyrics_track_matcher.dart';

class _AnchoredArtistIds {
  const _AnchoredArtistIds({
    this.deezerArtistId,
    this.deezerArtistPic,
    this.deezerTrackAnchored = false,
    this.itunesArtistId,
    this.itunesCountry = 'US',
    this.itunesTrackAnchored = false,
    this.canonicalName,
  });

  final String? deezerArtistId;
  final String? deezerArtistPic;
  final bool deezerTrackAnchored;
  final int? itunesArtistId;
  final String itunesCountry;
  final bool itunesTrackAnchored;
  final String? canonicalName;
}

class RemoteArtistCatalogRepository implements ArtistCatalogRepository {
  RemoteArtistCatalogRepository({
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

  static final RegExp _tributeNoise = RegExp(
    r'\b(?:tribute|karaoke|lullaby|lullabies|8[\s-]*bit|music\s+box|piano\s+tribute|string\s+quartet|in\s+the\s+style\s+of|made\s+famous\s+by|originally\s+performed\s+by|instrumental\s+versions?)\b',
    caseSensitive: false,
  );

  static final RegExp _collabSplit = RegExp(
    r'\s*(?:,|&|\bx\b|\bfeat\.?|\bft\.?|\bfeaturing|\bwith)\s*',
    caseSensitive: false,
  );

  final Map<String, ArtistCatalogDetails> _cache = {};

  @override
  Future<ArtistCatalogDetails?> resolveArtist({
    String? artistName,
    Track? seedTrack,
  }) async {
    final resolvedTargetName = _resolveTargetArtistName(
      artistName: artistName,
      seedTrack: seedTrack,
    );
    if (resolvedTargetName.isEmpty) return null;

    final allLibraryTracks = await _tracks.getTracks();
    final prelimLibraryTracks = _filterLibraryTracksForArtist(
      allLibraryTracks,
      resolvedTargetName,
      seedTrack: seedTrack,
      explicitArtistName: artistName,
    );

    final anchorTracks = <Track>[
      if (seedTrack != null && seedTrack.title.trim().isNotEmpty) seedTrack,
      for (final lib in prelimLibraryTracks)
        if (seedTrack == null || lib.id != seedTrack.id) lib,
    ];

    final anchorSig = anchorTracks.take(3).map((t) => _norm(t.title)).join(',');
    final cacheKey = '${_norm(resolvedTargetName)}|$anchorSig';

    ArtistCatalogDetails? raw = _cache[cacheKey];
    if (raw == null) {
      final anchored = await _anchorArtistIds(
        targetArtist: resolvedTargetName,
        anchorTracks: anchorTracks,
      );
      raw = await _buildFromAnchoredProviders(
        targetArtist: anchored.canonicalName ?? resolvedTargetName,
        requestedArtist: resolvedTargetName,
        anchored: anchored,
      );
      if (raw != null) {
        if (_cache.length >= 64) {
          _cache.remove(_cache.keys.first);
        }
        _cache[cacheKey] = raw;
      }
    }

    final matchedLibraryTracks = _filterLibraryTracksForArtist(
      allLibraryTracks,
      raw?.name ?? resolvedTargetName,
      seedTrack: seedTrack,
      explicitArtistName: artistName,
      extraAlias: resolvedTargetName,
    );
    final localArtistId = matchedLibraryTracks
        .expand((t) => t.artists)
        .map((a) => a.id)
        .firstOrNull;

    if (raw == null) {
      if (matchedLibraryTracks.isEmpty) return null;
      return ArtistCatalogDetails(
        id: 'local:${_norm(resolvedTargetName)}',
        name: resolvedTargetName,
        imageUrl: matchedLibraryTracks
            .map((t) => t.imageUrl)
            .whereType<String>()
            .firstOrNull,
        libraryTracks: matchedLibraryTracks,
        localArtistId: localArtistId,
      );
    }

    final enrichedPopular = [
      for (final item in raw.popularTracks)
        _attachLibraryTrack(item, matchedLibraryTracks),
    ];

    return ArtistCatalogDetails(
      id: raw.id,
      name: raw.name,
      imageUrl:
          raw.imageUrl ??
          matchedLibraryTracks
              .map((t) => t.imageUrl)
              .whereType<String>()
              .firstOrNull,
      genre: raw.genre,
      popularTracks: enrichedPopular,
      albums: raw.albums,
      libraryTracks: matchedLibraryTracks,
      localArtistId: localArtistId,
    );
  }

  String _resolveTargetArtistName({String? artistName, Track? seedTrack}) {
    final trimmedExplicit = artistName?.trim() ?? '';

    if (seedTrack != null) {
      final seedArtistNames = seedTrack.artists
          .map((a) => a.name.trim())
          .where((n) => n.isNotEmpty)
          .toList();
      final explicitMatchesSeedPrimary =
          trimmedExplicit.isEmpty ||
          seedArtistNames.isEmpty ||
          _norm(trimmedExplicit) == _norm(seedArtistNames.first);

      if (explicitMatchesSeedPrimary) {
        final cand = _matcher.buildSearchCandidate(
          LyricsRequest(
            trackId: seedTrack.id,
            title: seedTrack.title,
            artists: [
              if (trimmedExplicit.isNotEmpty) trimmedExplicit,
              ...seedArtistNames,
            ],
            duration: seedTrack.duration == Duration.zero
                ? null
                : seedTrack.duration,
          ),
        );
        final resolved = _extractPrimaryArtistCredit(
          LyricsTrackMatcher.canonicalizeChannelArtist(cand.artist),
          seedTrack: seedTrack,
        );
        if (resolved.isNotEmpty) return resolved;
      }
    }

    if (trimmedExplicit.isNotEmpty) {
      return _extractPrimaryArtistCredit(
        LyricsTrackMatcher.canonicalizeChannelArtist(trimmedExplicit),
        seedTrack: seedTrack,
      );
    }
    return '';
  }

  String _extractPrimaryArtistCredit(String raw, {Track? seedTrack}) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    final parts = trimmed
        .split(_collabSplit)
        .map(LyricsTrackMatcher.canonicalizeChannelArtist)
        .where((p) => p.isNotEmpty)
        .toList();
    if (parts.length <= 1) return parts.firstOrNull ?? trimmed;

    if (seedTrack != null) {
      for (final a in seedTrack.artists) {
        final seedClean = _norm(
          LyricsTrackMatcher.canonicalizeChannelArtist(a.name),
        );
        for (final part in parts) {
          if (_norm(part) == seedClean) return part;
        }
      }
    }
    return parts.first;
  }

  /// Anchors to the EXACT artist ID via known tracks first (`seedTrack` +
  /// matching local library tracks), preventing homonym collisions such as:
  /// - Russian rapper `ROCKET` (`323627991`) vs American rock band `Rocket` (`323623071`)
  /// - Russian rapper `BATO` (`1473810401`) vs German rapper `BATO` (`4939464`)
  ///
  /// Crucially, once ANY provider is track-anchored, we NEVER run an unverified
  /// name-only `search/artist` on the other provider!
  Future<_AnchoredArtistIds> _anchorArtistIds({
    required String targetArtist,
    required List<Track> anchorTracks,
  }) async {
    String? dzId;
    String? dzPic;
    var dzAnchored = false;
    int? itId;
    var itCountry = 'US';
    var itAnchored = false;
    String? canonicalName;

    final allowedNorms = _allowedArtistNorms(targetArtist);
    final targetNorm = _norm(targetArtist);

    // 1. Track-verified anchoring across up to 4 known tracks for this artist.
    for (final track in anchorTracks.take(4)) {
      if (dzAnchored && itAnchored) break;
      final cleanTitle = _cleanSeedTitle(track);
      final targetTitleNorm = _norm(cleanTitle);
      if (targetTitleNorm.isEmpty) continue;
      final seedMs = track.duration.inMilliseconds;

      final tasks = <Future<void>>[];

      if (!dzAnchored) {
        tasks.add(() async {
          final hit = await _findDeezerArtistByTrack(
            targetArtist: targetArtist,
            cleanTitle: cleanTitle,
            targetTitleNorm: targetTitleNorm,
            seedMs: seedMs,
            allowedNorms: allowedNorms,
          );
          if (hit != null) {
            dzId = hit.id;
            dzPic = hit.pic;
            dzAnchored = true;
            canonicalName ??= hit.name;
          }
        }());
      }

      if (!itAnchored) {
        tasks.add(() async {
          final hit = await _findItunesArtistByTrack(
            targetArtist: targetArtist,
            cleanTitle: cleanTitle,
            targetTitleNorm: targetTitleNorm,
            seedMs: seedMs,
            targetNorm: targetNorm,
            allowedNorms: allowedNorms,
          );
          if (hit != null) {
            itId = hit.id;
            itCountry = hit.country;
            itAnchored = true;
            canonicalName ??= hit.name;
          }
        }());
      }

      await Future.wait(tasks);
      // As soon as at least one provider is track-verified by the primary seed
      // track, we only continue if we have another local track that might fill
      // in the second provider safely via track verification.
      if (dzAnchored && itAnchored) break;
    }

    if (dzAnchored || itAnchored) {
      return _AnchoredArtistIds(
        deezerArtistId: dzId,
        deezerArtistPic: dzPic,
        deezerTrackAnchored: dzAnchored,
        itunesArtistId: itId,
        itunesCountry: itCountry,
        itunesTrackAnchored: itAnchored,
        canonicalName: canonicalName,
      );
    }

    // 2. Smart cross-provider name resolution ONLY when NO track could anchor
    // either provider (e.g. brand-new artist with 0 catalog tracks in library).
    return _anchorBySmartNameOverlap(
      targetArtist: targetArtist,
      allowedNorms: allowedNorms,
    );
  }

  String _cleanSeedTitle(Track track) {
    final search = _matcher.buildSearchCandidate(
      LyricsRequest(
        trackId: track.id,
        title: track.title,
        artists: track.artists.map((a) => a.name).toList(),
      ),
    );
    return _matcher
        .stripBenignTitleNoise(search.title)
        .replaceAll('+', ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  Future<({String id, String name, String? pic})?> _findDeezerArtistByTrack({
    required String targetArtist,
    required String cleanTitle,
    required String targetTitleNorm,
    required int seedMs,
    required Set<String> allowedNorms,
  }) async {
    final queries = [
      'artist:"$targetArtist" track:"$cleanTitle"',
      '$targetArtist $cleanTitle',
    ];
    final responses = await Future.wait(
      queries.map(
        (q) => _dio
            .get<dynamic>(
              'https://api.deezer.com/search',
              queryParameters: {'q': q, 'limit': 12},
              options: Options(
                responseType: ResponseType.json,
                validateStatus: (s) => s != null && s >= 200 && s < 300,
              ),
            )
            .catchError(
              (_) => Response<dynamic>(
                requestOptions: RequestOptions(path: '/search'),
              ),
            ),
      ),
    );

    for (final resp in responses) {
      final data = resp.data;
      if (data is! Map || data['data'] is! List) continue;
      for (final raw in (data['data'] as List).whereType<Map>()) {
        final rawTitle = raw['title'] as String? ?? '';
        final hitTitle = _norm(_matcher.stripBenignTitleNoise(rawTitle));
        if (hitTitle != targetTitleNorm) continue;

        final albumMap = raw['album'];
        final albumTitle = albumMap is Map
            ? (albumMap['title'] as String? ?? '')
            : '';
        if (_tributeNoise.hasMatch(rawTitle) ||
            _tributeNoise.hasMatch(albumTitle)) {
          continue;
        }

        final durMs = ((raw['duration'] as num?)?.toInt() ?? 0) * 1000;
        if (seedMs > 0 && durMs > 0 && (seedMs - durMs).abs() > 15000) {
          continue;
        }

        final artistMap = raw['artist'];
        if (artistMap is Map && artistMap['id'] != null) {
          final aName = (artistMap['name'] as String? ?? '').trim();
          if (!_tributeNoise.hasMatch(aName) &&
              _artistMatchesSet(aName, allowedNorms)) {
            return (
              id: artistMap['id'].toString(),
              name: aName,
              pic:
                  (artistMap['picture_xl'] as String?) ??
                  (artistMap['picture_big'] as String?),
            );
          }
        }

        final contribs = raw['contributors'];
        if (contribs is List) {
          for (final c in contribs.whereType<Map>()) {
            final cName = (c['name'] as String? ?? '').trim();
            if (c['id'] != null &&
                !_tributeNoise.hasMatch(cName) &&
                _artistMatchesSet(cName, allowedNorms)) {
              return (
                id: c['id'].toString(),
                name: cName,
                pic:
                    (c['picture_xl'] as String?) ??
                    (c['picture_big'] as String?),
              );
            }
          }
        }
      }
    }
    return null;
  }

  Future<({int id, String name, String country})?> _findItunesArtistByTrack({
    required String targetArtist,
    required String cleanTitle,
    required String targetTitleNorm,
    required int seedMs,
    required String targetNorm,
    required Set<String> allowedNorms,
  }) async {
    const countries = ['RU', 'US'];
    final responses = await Future.wait(
      countries.map(
        (country) => _dio
            .get<dynamic>(
              'https://itunes.apple.com/search',
              queryParameters: {
                'term': '$targetArtist $cleanTitle',
                'entity': 'song',
                'country': country,
                'limit': 12,
              },
              options: Options(
                responseType: ResponseType.plain,
                validateStatus: (s) => s != null && s >= 200 && s < 300,
              ),
            )
            .catchError(
              (_) => Response<dynamic>(
                requestOptions: RequestOptions(path: '/search'),
              ),
            ),
      ),
    );

    ({int id, String name, String country})? collabFallback;

    for (var i = 0; i < countries.length; i++) {
      final country = countries[i];
      final rawBody = responses[i].data;
      if (rawBody == null) continue;
      Map<String, dynamic> map;
      try {
        map = _decodeMap(rawBody);
      } catch (_) {
        continue;
      }
      final results = map['results'];
      if (results is! List) continue;

      for (final raw in results.whereType<Map>()) {
        final rawTrack = raw['trackName'] as String? ?? '';
        final hitTitle = _norm(_matcher.stripBenignTitleNoise(rawTrack));
        if (hitTitle != targetTitleNorm) continue;

        final aName = (raw['artistName'] as String? ?? '').trim();
        final cName = (raw['collectionName'] as String? ?? '').trim();
        if (_tributeNoise.hasMatch(rawTrack) ||
            _tributeNoise.hasMatch(aName) ||
            _tributeNoise.hasMatch(cName)) {
          continue;
        }

        final hitMs = (raw['trackTimeMillis'] as num?)?.toInt() ?? 0;
        if (seedMs > 0 && hitMs > 0 && (seedMs - hitMs).abs() > 15000) {
          continue;
        }

        final aid = (raw['artistId'] as num?)?.toInt();
        if (aid == null || !_artistMatchesSet(aName, allowedNorms)) continue;

        // Prefer exact solo artist credit over multi-artist collab credit
        // (since on a collab track, iTunes `artistId` may point to the first
        // collaborator rather than the second).
        final cleanHitNorm = _norm(
          LyricsTrackMatcher.canonicalizeChannelArtist(aName),
        );
        if (allowedNorms.contains(cleanHitNorm) || cleanHitNorm == targetNorm) {
          return (id: aid, name: aName, country: country);
        }
        // Only use collab fallback if targetArtist is the FIRST artist listed.
        final firstPart = aName.split(_collabSplit).first.trim();
        if (allowedNorms.contains(
          _norm(LyricsTrackMatcher.canonicalizeChannelArtist(firstPart)),
        )) {
          collabFallback ??= (id: aid, name: firstPart, country: country);
        }
      }
    }
    return collabFallback;
  }

  Future<_AnchoredArtistIds> _anchorBySmartNameOverlap({
    required String targetArtist,
    required Set<String> allowedNorms,
  }) async {
    final isAllCapsStylized =
        targetArtist.length >= 3 &&
        targetArtist == targetArtist.toUpperCase() &&
        targetArtist != targetArtist.toLowerCase();

    final dzFuture = _dio
        .get<dynamic>(
          'https://api.deezer.com/search/artist',
          queryParameters: {'q': targetArtist, 'limit': 8},
          options: Options(
            responseType: ResponseType.json,
            validateStatus: (s) => s != null && s >= 200 && s < 300,
          ),
        )
        .catchError(
          (_) => Response<dynamic>(
            requestOptions: RequestOptions(path: '/search/artist'),
          ),
        );

    final itFutures = ['RU', 'US'].map(
      (c) => _dio
          .get<dynamic>(
            'https://itunes.apple.com/search',
            queryParameters: {
              'term': targetArtist,
              'entity': 'musicArtist',
              'country': c,
              'limit': 6,
            },
            options: Options(
              responseType: ResponseType.plain,
              validateStatus: (s) => s != null && s >= 200 && s < 300,
            ),
          )
          .catchError(
            (_) => Response<dynamic>(
              requestOptions: RequestOptions(path: '/search'),
            ),
          ),
    );

    final results = await Future.wait([dzFuture, ...itFutures]);

    final dzCands = <({String id, String name, String? pic, int fans})>[];
    final dzData = results[0].data;
    if (dzData is Map && dzData['data'] is List) {
      for (final raw in (dzData['data'] as List).whereType<Map>()) {
        final name = (raw['name'] as String? ?? '').trim();
        if (raw['id'] != null &&
            !_tributeNoise.hasMatch(name) &&
            allowedNorms.contains(_norm(name))) {
          dzCands.add((
            id: raw['id'].toString(),
            name: name,
            pic:
                (raw['picture_xl'] as String?) ??
                (raw['picture_big'] as String?),
            fans: (raw['nb_fan'] as num?)?.toInt() ?? 0,
          ));
          if (dzCands.length >= 3) break;
        }
      }
    }

    final itCands = <({int id, String name, String country, int rank})>[];
    final seenIt = <int>{};
    const countries = ['RU', 'US'];
    for (var ci = 0; ci < countries.length; ci++) {
      final body = results[ci + 1].data;
      if (body == null) continue;
      Map<String, dynamic> map;
      try {
        map = _decodeMap(body);
      } catch (_) {
        continue;
      }
      final list = map['results'];
      if (list is! List) continue;
      var rank = 0;
      for (final raw in list.whereType<Map>()) {
        final aid = (raw['artistId'] as num?)?.toInt();
        final name = (raw['artistName'] as String? ?? '').trim();
        if (aid != null &&
            !_tributeNoise.hasMatch(name) &&
            allowedNorms.contains(_norm(name)) &&
            seenIt.add(aid)) {
          itCands.add((
            id: aid,
            name: name,
            country: countries[ci],
            rank: rank,
          ));
          if (itCands.length >= 3) break;
        }
        rank++;
      }
    }

    if (dzCands.isEmpty && itCands.isEmpty) {
      return const _AnchoredArtistIds();
    }

    // If only one side has candidates or unambiguous single candidate, return.
    if (dzCands.length <= 1 && itCands.isEmpty) {
      final dz = dzCands.first;
      return _AnchoredArtistIds(
        deezerArtistId: dz.id,
        deezerArtistPic: dz.pic,
        canonicalName: dz.name,
      );
    }
    if (itCands.length <= 1 && dzCands.isEmpty) {
      final it = itCands.first;
      return _AnchoredArtistIds(
        itunesArtistId: it.id,
        itunesCountry: it.country,
        canonicalName: it.name,
      );
    }

    // Fetch album titles for top candidates to verify cross-provider identity.
    final dzAlbumSets = <String, Set<String>>{};
    final itAlbumSets = <int, Set<String>>{};

    await Future.wait([
      for (final dz in dzCands)
        _dio
            .get<dynamic>(
              'https://api.deezer.com/artist/${dz.id}/albums',
              queryParameters: {'limit': 25},
              options: Options(validateStatus: (_) => true),
            )
            .then((r) {
              final d = r.data;
              if (d is Map && d['data'] is List) {
                dzAlbumSets[dz.id] = {
                  for (final x in (d['data'] as List).whereType<Map>())
                    if (_normAlbumKey(x['title'] as String? ?? '').length >= 3)
                      _normAlbumKey(x['title'] as String? ?? ''),
                };
              }
            })
            .catchError((_) {}),
      for (final it in itCands)
        _dio
            .get<dynamic>(
              'https://itunes.apple.com/lookup',
              queryParameters: {
                'id': it.id,
                'entity': 'album',
                'country': it.country,
                'limit': 25,
              },
              options: Options(
                responseType: ResponseType.plain,
                validateStatus: (_) => true,
              ),
            )
            .then((r) {
              final map = _decodeMap(r.data);
              final list = map['results'];
              if (list is List) {
                itAlbumSets[it.id] = {
                  for (final x in list.whereType<Map>())
                    if (x['wrapperType'] == 'collection' &&
                        _normAlbumKey(
                              x['collectionName'] as String? ?? '',
                            ).length >=
                            3)
                      _normAlbumKey(x['collectionName'] as String? ?? ''),
                };
              }
            })
            .catchError((_) {}),
    ]);

    double bestPairScore = -1e9;
    ({String id, String name, String? pic, int fans})? bestDz;
    ({int id, String name, String country, int rank})? bestIt;

    for (final dz in dzCands) {
      final dzAlbs = dzAlbumSets[dz.id] ?? const {};
      for (final it in itCands) {
        final itAlbs = itAlbumSets[it.id] ?? const {};
        final overlapCount = dzAlbs.intersection(itAlbs).length;
        if (overlapCount == 0) continue;

        var score = 100.0 + math.min(overlapCount, 5) * 8.0;
        score -= it.rank * 6.0;
        score += math.log(dz.fans + 1) * 2.5;
        if (isAllCapsStylized &&
            (it.name == targetArtist || dz.name == targetArtist)) {
          score += 18.0;
        }
        if (score > bestPairScore) {
          bestPairScore = score;
          bestDz = dz;
          bestIt = it;
        }
      }
    }

    if (bestDz != null && bestIt != null) {
      return _AnchoredArtistIds(
        deezerArtistId: bestDz.id,
        deezerArtistPic: bestDz.pic,
        itunesArtistId: bestIt.id,
        itunesCountry: bestIt.country,
        canonicalName: isAllCapsStylized && bestIt.name == targetArtist
            ? bestIt.name
            : bestDz.name,
      );
    }

    // No overlap found: pick highest-scoring individual candidate without mixing
    // potentially unrelated homonyms across providers.
    if (itCands.isNotEmpty) {
      itCands.sort((a, b) {
        final aCaps = isAllCapsStylized && a.name == targetArtist ? 1 : 0;
        final bCaps = isAllCapsStylized && b.name == targetArtist ? 1 : 0;
        if (aCaps != bCaps) return bCaps.compareTo(aCaps);
        return a.rank.compareTo(b.rank);
      });
      final topIt = itCands.first;
      if (dzCands.isEmpty ||
          (isAllCapsStylized && topIt.name == targetArtist)) {
        return _AnchoredArtistIds(
          itunesArtistId: topIt.id,
          itunesCountry: topIt.country,
          canonicalName: topIt.name,
        );
      }
    }

    dzCands.sort((a, b) => b.fans.compareTo(a.fans));
    final topDz = dzCands.first;
    return _AnchoredArtistIds(
      deezerArtistId: topDz.id,
      deezerArtistPic: topDz.pic,
      canonicalName: topDz.name,
    );
  }

  Future<ArtistCatalogDetails?> _buildFromAnchoredProviders({
    required String targetArtist,
    required String requestedArtist,
    required _AnchoredArtistIds anchored,
  }) async {
    final popular = <AlbumTrackItem>[];
    final albums = <ArtistAlbumSummary>[];
    final seenAlbumNorms = <String>{};
    String? portrait = anchored.deezerArtistPic;
    String? genre;
    var displayName = targetArtist;
    final allowedNorms = _allowedArtistNorms(requestedArtist)
      ..addAll(_allowedArtistNorms(targetArtist));

    // Prefer ALL-CAPS stylization when user/uploader wrote `ROCKET`, `BATO`, `AQUAKEY`
    // and Deezer normalized casing to `Rocket` / `Bato`.
    if (requestedArtist.length >= 3 &&
        requestedArtist == requestedArtist.toUpperCase() &&
        requestedArtist != requestedArtist.toLowerCase() &&
        _norm(requestedArtist) == _norm(displayName)) {
      displayName = requestedArtist;
    }

    // 1. Fetch Deezer top tracks + albums when Deezer ID is known.
    if (anchored.deezerArtistId != null) {
      final dzId = anchored.deezerArtistId!;
      try {
        final responses = await Future.wait([
          _dio.get<dynamic>(
            'https://api.deezer.com/artist/$dzId/top',
            queryParameters: {'limit': 15},
            options: Options(validateStatus: (_) => true),
          ),
          _dio.get<dynamic>(
            'https://api.deezer.com/artist/$dzId/albums',
            queryParameters: {'limit': 35},
            options: Options(validateStatus: (_) => true),
          ),
          if (portrait == null)
            _dio.get<dynamic>(
              'https://api.deezer.com/artist/$dzId',
              options: Options(validateStatus: (_) => true),
            ),
        ]);

        if (portrait == null && responses.length >= 3) {
          final info = responses[2].data;
          if (info is Map) {
            portrait =
                (info['picture_xl'] as String?) ??
                (info['picture_big'] as String?);
          }
        }

        final topData = responses[0].data;
        if (topData is Map && topData['data'] is List) {
          var idx = 1;
          for (final raw in (topData['data'] as List).whereType<Map>()) {
            final id = raw['id']?.toString() ?? '$idx';
            final title = (raw['title'] as String? ?? '').trim();
            if (title.isEmpty || _tributeNoise.hasMatch(title)) continue;
            final artistMap = raw['artist'];
            final artist = artistMap is Map
                ? (artistMap['name'] as String? ?? displayName).trim()
                : displayName;
            final durSec = (raw['duration'] as num?)?.toInt() ?? 0;
            popular.add(
              AlbumTrackItem(
                id: 'deezer:$id',
                trackNumber: idx++,
                title: title,
                artist: artist,
                duration: Duration(seconds: durSec),
              ),
            );
          }
        }

        final albumsData = responses[1].data;
        if (albumsData is Map && albumsData['data'] is List) {
          for (final raw in (albumsData['data'] as List).whereType<Map>()) {
            final id = raw['id']?.toString();
            final title = (raw['title'] as String? ?? '').trim();
            if (id == null || title.isEmpty || _tributeNoise.hasMatch(title)) {
              continue;
            }
            if (!seenAlbumNorms.add(_normAlbumKey(title))) continue;
            final recordType = (raw['record_type'] as String? ?? 'album')
                .toLowerCase();
            final releaseDate = raw['release_date'] as String?;
            final year = releaseDate != null && releaseDate.length >= 4
                ? int.tryParse(releaseDate.substring(0, 4))
                : null;
            albums.add(
              ArtistAlbumSummary(
                id: 'deezer:$id',
                title: title,
                artist: displayName,
                artworkUrl:
                    (raw['cover_xl'] as String?) ??
                    (raw['cover_big'] as String?) ??
                    (raw['cover_medium'] as String?),
                releaseYear: year,
                isSingle: recordType == 'single' || recordType == 'ep',
              ),
            );
          }
        }
      } catch (_) {}
    }

    // 2. Fetch or supplement from iTunes Lookup when iTunes ID is anchored.
    if (anchored.itunesArtistId != null) {
      final aid = anchored.itunesArtistId!;
      final country = anchored.itunesCountry;
      try {
        final responses = await Future.wait([
          _dio.get<dynamic>(
            'https://itunes.apple.com/lookup',
            queryParameters: {
              'id': aid,
              'entity': 'song',
              'country': country,
              'limit': 25,
            },
            options: Options(
              responseType: ResponseType.plain,
              validateStatus: (_) => true,
            ),
          ),
          _dio.get<dynamic>(
            'https://itunes.apple.com/lookup',
            queryParameters: {
              'id': aid,
              'entity': 'album',
              'country': country,
              'limit': 35,
            },
            options: Options(
              responseType: ResponseType.plain,
              validateStatus: (_) => true,
            ),
          ),
        ]);

        if (responses[0].statusCode == 200) {
          final map = _decodeMap(responses[0].data);
          final list = map['results'];
          if (list is List) {
            var idx = 1;
            final seenTitles = <String>{};
            for (final raw in list.whereType<Map>()) {
              if (raw['wrapperType'] == 'artist') {
                genre ??= (raw['primaryGenreName'] as String?)?.trim();
                continue;
              }
              if (popular.isNotEmpty) continue;
              if (raw['wrapperType'] == 'track' && raw['kind'] == 'song') {
                final tid = raw['trackId']?.toString() ?? '$idx';
                final title = (raw['trackName'] as String? ?? '').trim();
                if (title.isEmpty ||
                    _tributeNoise.hasMatch(title) ||
                    !seenTitles.add(_norm(title))) {
                  continue;
                }
                final durMs = (raw['trackTimeMillis'] as num?)?.toInt() ?? 0;
                popular.add(
                  AlbumTrackItem(
                    id: 'itunes:$tid',
                    trackNumber: idx++,
                    title: title,
                    artist: (raw['artistName'] as String? ?? displayName)
                        .trim(),
                    duration: Duration(milliseconds: durMs),
                  ),
                );
                if (popular.length >= 15) break;
              }
            }
          }
        }

        if (responses[1].statusCode == 200) {
          final map = _decodeMap(responses[1].data);
          final list = map['results'];
          if (list is List) {
            for (final raw in list.whereType<Map>()) {
              if (raw['wrapperType'] == 'artist') {
                genre ??= (raw['primaryGenreName'] as String?)?.trim();
                continue;
              }
              if (raw['wrapperType'] == 'collection') {
                final cid = raw['collectionId']?.toString();
                final title = (raw['collectionName'] as String? ?? '').trim();
                final colArtistId = (raw['artistId'] as num?)?.toInt();
                final colArtistName = (raw['artistName'] as String? ?? '')
                    .trim();
                if (cid == null ||
                    title.isEmpty ||
                    _tributeNoise.hasMatch(title)) {
                  continue;
                }
                // Exclude guest features on other artists' singles while
                // keeping solo & duo releases (`JEEMBO & BATO`, `WHITENER & AQUAKEY`).
                if (colArtistId != aid &&
                    !_artistMatchesSet(colArtistName, allowedNorms)) {
                  continue;
                }
                if (!seenAlbumNorms.add(_normAlbumKey(title))) continue;
                final trackCount = (raw['trackCount'] as num?)?.toInt();
                final releaseDate = raw['releaseDate'] as String?;
                final year = releaseDate != null && releaseDate.length >= 4
                    ? int.tryParse(releaseDate.substring(0, 4))
                    : null;
                final art = (raw['artworkUrl100'] as String?)?.replaceAll(
                  '100x100bb',
                  '600x600bb',
                );
                albums.add(
                  ArtistAlbumSummary(
                    id: 'itunes:$cid',
                    title: title,
                    artist: displayName,
                    artworkUrl: art,
                    releaseYear: year,
                    trackCount: trackCount,
                    isSingle:
                        (trackCount != null && trackCount <= 3) ||
                        title.toLowerCase().endsWith('- single') ||
                        title.toLowerCase().endsWith('- ep'),
                  ),
                );
              }
            }
          }
        }
      } catch (_) {}
    }

    // 3. If anchored on iTunes without a Deezer artist portrait (`picture_xl`),
    // try fetching ONLY a verified portrait from Deezer by matching an exact
    // known album title (so homonym artists never pollute the discography!).
    if (portrait == null && albums.isNotEmpty) {
      portrait = await _tryFetchVerifiedDeezerPortrait(
        displayName: displayName,
        knownAlbums: albums,
        allowedNorms: allowedNorms,
      );
    }

    if (popular.isEmpty && albums.isEmpty) return null;

    // Sort studio albums first (newest -> oldest), then singles/EPs (newest -> oldest).
    albums.sort((a, b) {
      if (a.isSingle != b.isSingle) return a.isSingle ? 1 : -1;
      final ay = a.releaseYear ?? 0;
      final by = b.releaseYear ?? 0;
      return by.compareTo(ay);
    });

    portrait ??= albums
        .map((a) => a.artworkUrl)
        .whereType<String>()
        .firstOrNull;

    return ArtistCatalogDetails(
      id: anchored.deezerArtistId != null
          ? 'deezer:${anchored.deezerArtistId}'
          : 'itunes:${anchored.itunesArtistId}',
      name: displayName,
      imageUrl: portrait,
      genre: genre,
      popularTracks: popular,
      albums: albums,
    );
  }

  Future<String?> _tryFetchVerifiedDeezerPortrait({
    required String displayName,
    required List<ArtistAlbumSummary> knownAlbums,
    required Set<String> allowedNorms,
  }) async {
    final probeAlbum = knownAlbums
        .map(
          (a) => a.title
              .replaceFirst(
                RegExp(r'\s*-\s*(?:single|ep)$', caseSensitive: false),
                '',
              )
              .trim(),
        )
        .firstWhere((t) => t.length >= 3, orElse: () => '');
    if (probeAlbum.isEmpty) return null;
    final probeNorm = _normAlbumKey(probeAlbum);

    try {
      final resp = await _dio.get<dynamic>(
        'https://api.deezer.com/search',
        queryParameters: {'q': '$displayName $probeAlbum', 'limit': 8},
        options: Options(validateStatus: (_) => true),
      );
      final data = resp.data;
      if (data is Map && data['data'] is List) {
        for (final raw in (data['data'] as List).whereType<Map>()) {
          final albumMap = raw['album'];
          final artistMap = raw['artist'];
          if (albumMap is! Map || artistMap is! Map) continue;
          final aName = (artistMap['name'] as String? ?? '').trim();
          final albTitle = (albumMap['title'] as String? ?? '').trim();
          if (_artistMatchesSet(aName, allowedNorms) &&
              _normAlbumKey(albTitle) == probeNorm) {
            return (artistMap['picture_xl'] as String?) ??
                (artistMap['picture_big'] as String?);
          }
        }
      }
    } catch (_) {}
    return null;
  }

  List<Track> _filterLibraryTracksForArtist(
    List<Track> allTracks,
    String canonicalArtist, {
    Track? seedTrack,
    String? explicitArtistName,
    String? extraAlias,
  }) {
    final allowed = _allowedArtistNorms(canonicalArtist);
    if (extraAlias != null && extraAlias.trim().isNotEmpty) {
      allowed.addAll(_allowedArtistNorms(extraAlias));
    }

    final includeSeedDirectly =
        seedTrack != null &&
        (explicitArtistName == null ||
            explicitArtistName.trim().isEmpty ||
            seedTrack.artists.any(
              (a) => _norm(a.name) == _norm(explicitArtistName),
            ));

    final out = <Track>[];
    for (final t in allTracks) {
      if (includeSeedDirectly && t.id == seedTrack.id) {
        out.add(t);
        continue;
      }
      final cand = _matcher.buildSearchCandidate(
        LyricsRequest(
          trackId: t.id,
          title: t.title,
          artists: t.artists.map((a) => a.name).toList(),
        ),
      );
      final candNorm = _norm(
        LyricsTrackMatcher.canonicalizeChannelArtist(cand.artist),
      );
      if (allowed.contains(candNorm) ||
          t.artists.any((a) => _artistMatchesSet(a.name, allowed))) {
        out.add(t);
      }
    }
    return out;
  }

  AlbumTrackItem _attachLibraryTrack(
    AlbumTrackItem item,
    List<Track> artistLibraryTracks,
  ) {
    final targetTitle = _norm(_matcher.stripBenignTitleNoise(item.title));
    if (targetTitle.isEmpty) return item;
    for (final lib in artistLibraryTracks) {
      final libCand = _matcher.buildSearchCandidate(
        LyricsRequest(
          trackId: lib.id,
          title: lib.title,
          artists: lib.artists.map((a) => a.name).toList(),
        ),
      );
      if (_norm(_matcher.stripBenignTitleNoise(libCand.title)) == targetTitle) {
        return item.copyWith(localTrack: lib);
      }
    }
    return item;
  }

  static Set<String> _allowedArtistNorms(String artist) {
    final clean = LyricsTrackMatcher.canonicalizeChannelArtist(artist);
    final base = _norm(clean);
    final set = <String>{
      if (base.isNotEmpty) base,
      if (_norm(artist).isNotEmpty) _norm(artist),
    };
    if (base == 'frank ocean' || base == 'blonded') {
      set.addAll(['frank ocean', 'blonded']);
    }
    if (base == 'kanye west' || base == 'ye') {
      set.addAll(['kanye west', 'ye']);
    }
    if (base == 'a ap rocky' || base == 'asap rocky') {
      set.addAll(['a ap rocky', 'asap rocky']);
    }
    return set;
  }

  static bool _artistMatchesSet(String hitArtistRaw, Set<String> allowedNorms) {
    if (allowedNorms.isEmpty) return false;
    final clean = _norm(
      LyricsTrackMatcher.canonicalizeChannelArtist(hitArtistRaw),
    );
    if (allowedNorms.contains(clean)) return true;
    // Special symbol credit `¥$` for Kanye West & Ty Dolla $ign.
    if (allowedNorms.contains('kanye west') && hitArtistRaw.contains('¥\$')) {
      return true;
    }
    for (final part in hitArtistRaw.split(_collabSplit)) {
      final pNorm = _norm(LyricsTrackMatcher.canonicalizeChannelArtist(part));
      if (pNorm.isNotEmpty && allowedNorms.contains(pNorm)) {
        return true;
      }
    }
    return false;
  }

  static String _normAlbumKey(String value) {
    final stripped = value.replaceFirst(
      RegExp(r'\s*-\s*(?:single|ep)$', caseSensitive: false),
      '',
    );
    return _norm(stripped);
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
