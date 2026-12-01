import 'dart:convert';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/core/network/retry_policy.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/data/datasources/remote/youtube_track_source.dart';
import 'package:owlsonic/layers/domain/entities/operation_cancellation.dart';
import 'package:owlsonic/layers/domain/entities/resolved_track_input.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/repositories/track_source.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

class SpotifyTrackMetadata {
  const SpotifyTrackMetadata({
    required this.id,
    required this.title,
    required this.artists,
    required this.url,
    required this.duration,
    this.album,
    this.artworkUrl,
    this.year,
  });

  final String id;
  final String title;
  final List<String> artists;
  final String url;
  final Duration duration;
  final String? album;
  final String? artworkUrl;
  final int? year;
}

class SpotifyYoutubeMatcher {
  const SpotifyYoutubeMatcher();

  static const acceptanceThreshold = 0.72;

  double score(SpotifyTrackMetadata track, Video candidate) => _score(
    track,
    author: candidate.author,
    title: candidate.title,
    description: candidate.description,
    duration: candidate.duration,
    isOfficialHint: _isOfficial(candidate, track),
  );

  static const _variantMarkers = {
    'cover',
    'karaoke',
    'live',
    'remix',
    'instrumental',
    'nightcore',
    'slowed',
    'reverb',
    'sped',
    'tribute',
    '8d',
  };

  static const _harmlessBracketWords = {
    'official',
    'audio',
    'video',
    'music',
    'lyric',
    'lyrics',
    'visualizer',
    'visualiser',
    'hd',
    'hq',
    '4k',
    'explicit',
    'clean',
    'dirty',
    'version',
    'edit',
    'radio',
    'album',
    'single',
    'original',
    'mix',
    'remaster',
    'remastered',
    'full',
    'mv',
  };

  static const _connectorWords = {'feat', 'ft', 'featuring'};

  /// Official Artist Channels and monikers whose channel display name differs
  /// from the credited artist name on Spotify / SoundCloud.
  static const _artistAliasGroups = <Set<String>>[
    {'frank ocean', 'blonded', 'christopher breaux'},
    {'kanye west', 'ye', 'ys'},
    {'jay z', 'jayz'},
    {'the weeknd', 'abel tesfaye'},
    {'childish gambino', 'donald glover'},
    {'travis scott', 'cactus jack'},
    {'mf doom', 'madvillain'},
  ];

  double _score(
    SpotifyTrackMetadata track, {
    required String author,
    required String title,
    String description = '',
    required Duration? duration,
    Duration? maxDurationDelta,
    bool isOfficialHint = false,
  }) {
    final rawTarget = _rawTokens('${track.artists.join(' ')} ${track.title}');
    final rawCandidate = _rawTokens('$author $title');
    final targetVariants = rawTarget.intersection(_variantMarkers);
    final unexpected = rawCandidate
        .intersection(_variantMarkers)
        .difference(targetVariants);
    if (unexpected.isNotEmpty) return 0;

    final targetPart = _partNumber(track.title);
    final candidatePart = _partNumber(title);
    if (targetPart != null &&
        candidatePart != null &&
        targetPart != candidatePart) {
      return 0;
    }

    final textScore = _bestTextScore(
      track,
      author: author,
      title: title,
      description: description,
    );

    final candidateDuration = duration;
    var durationScore = isOfficialHint && textScore >= 0.85 ? 0.75 : 0.5;
    if (candidateDuration != null && track.duration > Duration.zero) {
      final delta = (candidateDuration - track.duration).abs().inMilliseconds;
      final maximum =
          maxDurationDelta?.inMilliseconds ??
          math.max(
            const Duration(seconds: 15).inMilliseconds,
            (track.duration.inMilliseconds * 0.08).round(),
          );
      if (delta > maximum) return 0;
      durationScore = 1 - (delta / maximum);
    }
    final result = textScore * 0.65 + durationScore * 0.35;
    return result.clamp(0, 1);
  }

  double _bestTextScore(
    SpotifyTrackMetadata track, {
    required String author,
    required String title,
    required String description,
  }) {
    final cleanCandidateTitle = _cleanTitle(title);
    final candidateTitleTokens = _tokenize(cleanCandidateTitle);
    final candidateCoreTitleTokens = _tokenize(
      _cleanTitle(title, stripFeatClause: true),
    );
    final authorTokens = _expandedAuthorTokens(
      author: author,
      description: description,
      artists: track.artists,
    );

    final targetCleanTitle = _cleanTitle(track.title);
    final targetCoreTitle = _cleanTitle(track.title, stripFeatClause: true);
    final allArtistTokens = <String>{
      for (final artist in track.artists) ..._artistTokens(artist),
    };
    final primaryArtistTokens = track.artists.isEmpty
        ? const <String>{}
        : _artistTokens(track.artists.first);

    final targetSets = <Set<String>>[
      {...allArtistTokens, ..._tokenize(targetCleanTitle)},
      if (primaryArtistTokens.isNotEmpty)
        {...primaryArtistTokens, ..._tokenize(targetCoreTitle)},
    ];

    final candidateSets = <Set<String>>[
      {...authorTokens, ...candidateTitleTokens},
      if (candidateCoreTitleTokens.isNotEmpty &&
          candidateCoreTitleTokens.length != candidateTitleTokens.length)
        {...authorTokens, ...candidateCoreTitleTokens},
      // Label / repost / compilation channels put "Artist - Song" in the title
      // while `author` is the channel handle. Score title-only only when the
      // title itself already names the artist so unrelated same-title tracks
      // from other bands never get a free pass.
      if (primaryArtistTokens.isNotEmpty &&
          _containsAllTokens(candidateTitleTokens, primaryArtistTokens))
        candidateTitleTokens,
    ];

    var best = 0.0;
    for (final target in targetSets) {
      if (target.isEmpty) continue;
      for (final candidate in candidateSets) {
        if (candidate.isEmpty) continue;
        final score = _diceWithWildcards(target, candidate);
        if (score > best) best = score;
      }
    }
    return best;
  }

  Video? best(
    SpotifyTrackMetadata track,
    Iterable<Video> candidates, {
    Set<String> excludedIds = const {},
  }) {
    Video? selected;
    var selectedScore = acceptanceThreshold;
    for (final candidate in candidates) {
      if (excludedIds.contains(candidate.id.value)) continue;
      final candidateScore = score(track, candidate);
      if (candidateScore < selectedScore) continue;
      if (candidateScore == selectedScore && selected != null) {
        final candidateOfficial = _isOfficial(candidate, track);
        final selectedOfficial = _isOfficial(selected, track);
        if (!candidateOfficial || selectedOfficial) continue;
      }
      selected = candidate;
      selectedScore = candidateScore;
    }
    return selected;
  }

  /// SoundCloud fallback. Only genuine SoundCloud candidates within a 15-second
  /// duration tolerance and without unrequested remix/karaoke/live/cover tags
  /// are accepted.
  TrackPreview? bestPreview(
    SpotifyTrackMetadata track,
    Iterable<TrackPreview> candidates, {
    Set<String> excludedIds = const {},
  }) {
    TrackPreview? selected;
    var selectedScore = acceptanceThreshold;
    for (final candidate in candidates) {
      if (excludedIds.contains(candidate.id)) continue;
      if (candidate.source != SourceType.soundcloud) continue;
      if (candidate.originalUrl.trim().isEmpty) continue;
      final duration = candidate.duration;
      if (duration == null || duration <= Duration.zero) continue;
      if (track.duration > Duration.zero &&
          (duration - track.duration).abs() > const Duration(seconds: 15)) {
        continue;
      }
      final candidateScore = _score(
        track,
        author: candidate.artist,
        title: candidate.title,
        duration: duration,
        maxDurationDelta: const Duration(seconds: 15),
      );
      if (candidateScore < selectedScore ||
          (selected != null && candidateScore == selectedScore)) {
        continue;
      }
      selected = candidate;
      selectedScore = candidateScore;
    }
    return selected;
  }

  static bool _isOfficial(Video video, [SpotifyTrackMetadata? track]) {
    final lowerAuthor = video.author.toLowerCase().trim();
    final lowerTitle = video.title.toLowerCase();
    final lowerDesc = video.description.toLowerCase();
    if (lowerAuthor.endsWith(' - topic') ||
        lowerAuthor.endsWith('vevo') ||
        lowerTitle.contains('official audio') ||
        lowerDesc.contains('provided to youtube by') ||
        lowerDesc.contains('auto-generated by youtube')) {
      return true;
    }
    if (track != null && track.artists.isNotEmpty) {
      final cleanAuthor = _normalizePlain(_cleanAuthor(video.author));
      final primary = _normalizePlain(track.artists.first);
      if (cleanAuthor.isNotEmpty &&
          (cleanAuthor == primary || _areArtistAliases(primary, cleanAuthor))) {
        return true;
      }
    }
    return false;
  }

  static String? _partNumber(String value) {
    final match = RegExp(
      r'\b(?:pt|part)\.?\s*([0-9]+|i{1,3}|iv|v)\b',
      caseSensitive: false,
    ).firstMatch(value);
    if (match == null) return null;
    return switch (match.group(1)!.toLowerCase()) {
      'i' => '1',
      'ii' => '2',
      'iii' => '3',
      'iv' => '4',
      'v' => '5',
      final digits => digits,
    };
  }

  static String _normalizeSymbols(String value) => value
      .toLowerCase()
      .replaceAll('¥\$', ' ys ')
      .replaceAllMapped(
        RegExp(r'(?<=\p{L})\$\$+(?!\p{L})', unicode: true),
        (_) => 'ss',
      )
      .replaceAllMapped(
        RegExp(r'(?<=\p{L})\$(?=\p{L})|(?<!\p{L})\$(?=\p{L})', unicode: true),
        (_) => 's',
      );

  static String _normalizePlain(String value) => _normalizeSymbols(value)
      .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ')
      .trim()
      .replaceAll(RegExp(r'\s+'), ' ');

  static Set<String> _artistTokens(String artist) {
    final normalized = _normalizePlain(artist);
    if (normalized.isEmpty) return const {};
    return normalized.split(' ').where((t) => t.isNotEmpty).toSet();
  }

  static bool _areArtistAliases(String a, String b) {
    if (a.isEmpty || b.isEmpty) return false;
    if (a == b) return true;
    for (final group in _artistAliasGroups) {
      if (group.contains(a) && group.contains(b)) return true;
    }
    return false;
  }

  static String _cleanAuthor(String author) => author
      .trim()
      .replaceFirst(RegExp(r'\s*-\s*topic$', caseSensitive: false), '')
      .replaceFirst(RegExp(r'(?<=.{2})vevo$', caseSensitive: false), '')
      .replaceFirst(
        RegExp(r'\s+official(?:\s+channel)?$', caseSensitive: false),
        '',
      )
      .trim();

  static Set<String> _expandedAuthorTokens({
    required String author,
    required String description,
    required List<String> artists,
  }) {
    final cleaned = _cleanAuthor(author);
    final tokens = _tokenize(cleaned).toSet();
    final plainAuthor = _normalizePlain(cleaned);
    final compactAuthor = plainAuthor.replaceAll(' ', '');
    final descTokens = description.isEmpty
        ? const <String>{}
        : _tokenize(description);
    final isArtTrackDesc =
        description.toLowerCase().contains('provided to youtube') ||
        description.contains('·');

    for (final artist in artists) {
      final artistTokenSet = _artistTokens(artist);
      if (artistTokenSet.isEmpty) continue;
      final plainArtist = artistTokenSet.join(' ');
      final compactArtist = artistTokenSet.join();

      // Handle concatenated channel names (e.g. KendrickLamarVEVO -> kendricklamar).
      if (compactArtist.length >= 4 &&
          compactAuthor.isNotEmpty &&
          (compactAuthor == compactArtist ||
              tokens.any((t) => t == compactArtist))) {
        tokens.addAll(artistTokenSet);
        continue;
      }

      // Handle official artist monikers / channel renames (e.g. Frank Ocean <-> Blonded, Kanye West <-> Ye).
      if (_areArtistAliases(plainArtist, plainAuthor)) {
        tokens.addAll(artistTokenSet);
        continue;
      }

      // YouTube Art Track descriptions explicitly credit the artist ("· Frank Ocean").
      if (isArtTrackDesc && _containsAllTokens(descTokens, artistTokenSet)) {
        tokens.addAll(artistTokenSet);
      }
    }
    return tokens;
  }

  static String _cleanTitle(String title, {bool stripFeatClause = false}) {
    var value = title;
    if (stripFeatClause) {
      value = value.replaceAllMapped(
        RegExp(
          r'[\(\[]\s*(?:feat\.?|ft\.?|featuring|with)\b[^\)\]]*[\)\]]',
          caseSensitive: false,
        ),
        (match) {
          final inner = _rawTokens(match.group(0)!);
          return inner.intersection(_variantMarkers).isEmpty
              ? ' '
              : match.group(0)!;
        },
      );
      value = value.replaceFirstMapped(
        RegExp(
          r'\s+(?:feat\.?|ft\.?|featuring)\s+[^(\[\-]+$',
          caseSensitive: false,
        ),
        (match) {
          final inner = _rawTokens(match.group(0)!);
          return inner.intersection(_variantMarkers).isEmpty
              ? ' '
              : match.group(0)!;
        },
      );
    }

    // Strip bracketed/parenthetical tags whose words are purely harmless
    // audio/video/remaster/quality labels (never stripping covers/remixes/live).
    value = value.replaceAllMapped(RegExp(r'\(([^)]*)\)|\[([^\]]*)\]'), (
      match,
    ) {
      final inner = match.group(1) ?? match.group(2) ?? '';
      final words = _rawTokens(inner);
      if (words.isEmpty) return ' ';
      final allHarmless = words.every(
        (w) =>
            _harmlessBracketWords.contains(w) ||
            RegExp(r'^(?:19|20)\d{2}$').hasMatch(w),
      );
      return allHarmless ? ' ' : match.group(0)!;
    });

    // Strip trailing Spotify/YouTube remaster & edition suffixes after a dash.
    value = value.replaceFirst(
      RegExp(
        r'\s+[-–—]\s*(?:(?:\d{4}\s+)?remaster(?:ed)?(?:\s+\d{4})?|(?:single|album|radio|explicit|clean)\s+(?:version|edit)|official\s+(?:audio|video|music\s+video|visualizer))\s*$',
        caseSensitive: false,
      ),
      ' ',
    );

    return value;
  }

  static Set<String> _rawTokens(String value) => _normalizeSymbols(value)
      .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ')
      .split(RegExp(r'\s+'))
      .where((token) => token.isNotEmpty)
      .toSet();

  static Set<String> _tokenize(String value) => _normalizeSymbols(value)
      .replaceAll(RegExp(r'[^\p{L}\p{N}*]+', unicode: true), ' ')
      .split(RegExp(r'\s+'))
      .map((token) => RegExp(r'^\*+$').hasMatch(token) ? '' : token)
      .where((token) => token.isNotEmpty && !_connectorWords.contains(token))
      .toSet();

  static bool _containsAllTokens(Set<String> haystack, Set<String> needles) =>
      needles.every(
        (needle) => haystack.any((token) => _tokensMatch(needle, token)),
      );

  static bool _tokensMatch(String a, String b) {
    if (a == b) return true;
    if (!a.contains('*') && !b.contains('*')) return false;
    final pattern = a.contains('*') ? a : b;
    final word = a.contains('*') ? b : a;
    if (word.contains('*')) {
      final pPrefix = pattern.split('*').first;
      final wPrefix = word.split('*').first;
      final pSuffix = pattern.split('*').last;
      final wSuffix = word.split('*').last;
      return (pPrefix.startsWith(wPrefix) || wPrefix.startsWith(pPrefix)) &&
          (pSuffix.endsWith(wSuffix) || wSuffix.endsWith(pSuffix));
    }
    final regex = RegExp(
      '^${pattern.split('*').map(RegExp.escape).join(r'\p{L}+')}\$',
      unicode: true,
    );
    return regex.hasMatch(word);
  }

  static double _diceWithWildcards(Set<String> a, Set<String> b) {
    if (a.isEmpty || b.isEmpty) return 0;
    final remainingB = b.toList();
    var matches = 0;
    for (final tokenA in a) {
      final exactIndex = remainingB.indexOf(tokenA);
      if (exactIndex >= 0) {
        matches++;
        remainingB.removeAt(exactIndex);
        continue;
      }
      final wildcardIndex = remainingB.indexWhere(
        (tokenB) => _tokensMatch(tokenA, tokenB),
      );
      if (wildcardIndex >= 0) {
        matches++;
        remainingB.removeAt(wildcardIndex);
      }
    }
    return 2 * matches / (a.length + b.length);
  }
}

/// Reads Spotify metadata from the public embed widget
/// (`open.spotify.com/embed/<type>/<id>`): no developer app, no sign-in.
/// Audio comes from the matched YouTube video, as before.
///
/// Limits of the embed: playlists list their first 100 tracks only, and
/// private playlists are not visible.
class SpotifyTrackSource
    implements TrackSource, TrackAudioFallback, TrackYoutubeAlternateFallback {
  SpotifyTrackSource({
    required YoutubeTrackSource youtube,
    TrackSource? soundcloud,
    Future<List<TrackPreview>> Function(String query)? soundcloudSearch,
    Dio? dio,
    SpotifyYoutubeMatcher matcher = const SpotifyYoutubeMatcher(),
    RetryPolicy? retryPolicy,
    Duration searchSpacing = const Duration(milliseconds: 400),
  }) : _youtube = youtube,
       _soundcloud = soundcloud,
       _soundcloudSearch = soundcloudSearch,
       _searchSpacing = searchSpacing,
       _dio =
           dio ??
           Dio(
             BaseOptions(
               connectTimeout: const Duration(seconds: 10),
               receiveTimeout: const Duration(seconds: 20),
               responseType: ResponseType.plain,
               headers: {'User-Agent': _browserUserAgent},
             ),
           ),
       _matcher = matcher,
       _retryPolicy = retryPolicy ?? RetryPolicy();

  final YoutubeTrackSource _youtube;

  /// Fallback audio when YouTube has no match or refuses this network.
  final TrackSource? _soundcloud;
  final Future<List<TrackPreview>> Function(String query)? _soundcloudSearch;

  /// Minimum gap between YouTube searches: a burst of them is what trips
  /// Google's abuse check on a big playlist.
  final Duration _searchSpacing;
  DateTime _nextSearchAt = DateTime.fromMillisecondsSinceEpoch(0);
  final Dio _dio;
  final SpotifyYoutubeMatcher _matcher;
  final RetryPolicy _retryPolicy;

  /// The embed answers non-browser agents with a bare shell page.
  static const _browserUserAgent =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/128.0 Safari/537.36';

  static const _shortHosts = {'spotify.link', 'spotify.app.link', 'spoti.fi'};

  static const _spotifyHosts = {
    'open.spotify.com',
    'play.spotify.com',
    ..._shortHosts,
  };

  @override
  SourceType get sourceType => SourceType.spotify;

  @override
  bool canHandle(String input) {
    if (input.trim().startsWith('spotify:')) return true;
    final uri = Uri.tryParse(input.trim());
    if (uri == null) return false;
    final host = uri.host.toLowerCase().replaceFirst('www.', '');
    return _spotifyHosts.contains(host);
  }

  @override
  Future<ResolvedTrackInput> resolve(String input) async {
    if (!canHandle(input)) throw UnsupportedSourceFailure(input);
    final parsed = await _parseInput(input);
    if (!const {'track', 'album', 'playlist'}.contains(parsed.type)) {
      throw const UnsupportedMediaFailure('Spotify entity');
    }
    if (parsed.type == 'track') {
      return _resolveSingleTrackWithFallback(parsed.id, parsed.url);
    }
    final entity = await _embedEntity(parsed.type, parsed.id);
    return _resolveCollection(entity, parsed.type, parsed.id, parsed.url);
  }

  Future<ResolvedTrackInput> _resolveSingleTrackWithFallback(
    String id,
    String url,
  ) async {
    SpotifyTrackMetadata metadata;
    try {
      final entity = await _embedEntity('track', id);
      metadata = _trackFromEntity(entity, url);
    } on ParseFailure {
      final oembed = await _tryOembedTrack(id, url);
      if (oembed == null) rethrow;
      metadata = oembed;
    }
    final preview = await _match(metadata);
    if (preview == null) throw const EmptyResultFailure('match Spotify track');
    return ResolvedTrackInput.single(preview);
  }

  Future<ResolvedTrackInput> _resolveCollection(
    Map<String, dynamic> entity,
    String type,
    String id,
    String url,
  ) {
    final isAlbum = type == 'album';
    final name = (entity['name'] ?? entity['title']) as String?;
    final cover = _largestImage(entity) ?? _coverArt(entity);
    final tracks = <SpotifyTrackMetadata>[];
    final issues = <TrackResolutionIssue>[];
    final rawItems = entity['trackList'];
    for (final item in rawItems is List ? rawItems : const []) {
      if (item is! Map<String, dynamic>) continue;
      // Podcast episodes can sit in playlists; they are not music.
      final entityType = item['entityType'];
      if (entityType != null && entityType != 'track') continue;
      final track = _trackFromListItem(
        item,
        album: isAlbum ? name : null,
        // Playlist items carry no per-track artwork; the album cover is
        // right for every album track.
        artworkUrl: isAlbum ? cover : null,
      );
      if (track != null) {
        tracks.add(track);
      } else {
        issues.add(
          TrackResolutionIssue(
            label: item['title']?.toString() ?? 'Spotify track',
            reason: TrackResolutionIssueReason.unavailable,
          ),
        );
      }
    }
    return _matchCollection(
      input: url,
      id: 'spotify:$type:$id',
      name: name ?? (isAlbum ? 'Spotify album' : 'Spotify playlist'),
      description: null,
      imageUrl: cover,
      tracks: tracks,
      parseIssues: issues,
    );
  }

  Future<ResolvedTrackInput> _matchCollection({
    required String input,
    required String id,
    required String name,
    required String? description,
    required String? imageUrl,
    required List<SpotifyTrackMetadata> tracks,
    List<TrackResolutionIssue> parseIssues = const [],
  }) async {
    final previews = <TrackPreview>[];
    final issues = [...parseIssues];
    var youtubeBotChecked = false;
    for (var start = 0; start < tracks.length; start += 3) {
      final batch = tracks.skip(start).take(3).toList();
      final matches = await Future.wait(
        batch.map(
          (track) => _matchSafely(
            track,
            skipYoutube: youtubeBotChecked,
            onYoutubeBotCheck: () => youtubeBotChecked = true,
          ),
        ),
      );
      var index = 0;
      for (final track in batch) {
        final match = matches[index++];
        if (match.preview == null) {
          issues.add(
            TrackResolutionIssue(
              label: '${track.artists.join(', ')} — ${track.title}',
              reason: match.failed
                  ? TrackResolutionIssueReason.unavailable
                  : TrackResolutionIssueReason.noMatch,
            ),
          );
        } else {
          previews.add(match.preview!);
        }
      }
    }
    if (previews.isEmpty) {
      throw const EmptyResultFailure('match Spotify collection');
    }
    return ResolvedTrackInput(
      input: input,
      sourceType: SourceType.spotify,
      tracks: previews,
      issues: issues,
      collection: ResolvedTrackCollection(
        id: id,
        name: name,
        description: description,
        imageUrl: imageUrl,
      ),
    );
  }

  /// One failed YouTube search (rate limit, captcha, network) must cost one
  /// track, not the whole album or playlist. A confirmed IP bot-check skips
  /// YouTube for the rest of the collection instead of hanging for minutes.
  Future<({TrackPreview? preview, bool failed})> _matchSafely(
    SpotifyTrackMetadata track, {
    bool skipYoutube = false,
    void Function()? onYoutubeBotCheck,
  }) async {
    for (var attempt = 1; ; attempt++) {
      try {
        return (
          preview: await _match(
            track,
            skipYoutube: skipYoutube,
            onYoutubeBotCheck: onYoutubeBotCheck,
          ),
          failed: false,
        );
      } catch (error, stackTrace) {
        final isBotCheck = error is YouTubeFailure && error.botCheck;
        if (isBotCheck) onYoutubeBotCheck?.call();
        if (!isBotCheck && attempt < 2) {
          await Future<void>.delayed(const Duration(milliseconds: 1500));
          continue;
        }
        await AppLogger.warning(
          'YouTube search for a Spotify track failed.',
          operation: 'spotify.match',
          error: error,
          stackTrace: stackTrace,
        );
        return (preview: null, failed: true);
      }
    }
  }

  /// YouTube first; SoundCloud when YouTube has no match or fails. A YouTube
  /// error is rethrown only when SoundCloud found nothing either, so the
  /// caller still retries and reports the track as unavailable.
  Future<TrackPreview?> _match(
    SpotifyTrackMetadata track, {
    bool skipYoutube = false,
    void Function()? onYoutubeBotCheck,
  }) async {
    Object? youtubeError;
    StackTrace? youtubeStack;
    if (!skipYoutube) {
      try {
        final youtube = await _matchYoutube(track);
        if (youtube != null) return youtube;
      } catch (error, stackTrace) {
        if (error is YouTubeFailure && error.botCheck) {
          onYoutubeBotCheck?.call();
        }
        youtubeError = error;
        youtubeStack = stackTrace;
      }
    }
    final soundcloud = await _matchSoundcloud(track);
    if (soundcloud != null) return soundcloud;
    if (youtubeError != null) {
      Error.throwWithStackTrace(youtubeError, youtubeStack!);
    }
    return null;
  }

  static List<String> _youtubeQueriesFor(SpotifyTrackMetadata track) {
    final queries = <String>[];
    void addQuery(String raw) {
      final clean = raw.trim().replaceAll(RegExp(r'\s+'), ' ');
      if (clean.isNotEmpty && !queries.contains(clean)) queries.add(clean);
    }

    final joinedArtists = track.artists.join(' ');
    if (joinedArtists.isEmpty) {
      addQuery('${track.title} audio');
      addQuery(track.title);
      return queries;
    }

    // Keep the exact 1-2 artist query first; for 3+ artist posse cuts (e.g.
    // Kanye West's "Monster"), lead with primary artist so YouTube search does
    // not drown in featured names.
    final leadArtists = track.artists.length <= 2
        ? joinedArtists
        : track.artists.first;
    addQuery('$leadArtists ${track.title} audio');

    final strippedTitle = SpotifyYoutubeMatcher._cleanTitle(
      track.title,
      stripFeatClause: true,
    ).trim();
    final primary = track.artists.first;
    addQuery('$primary ${strippedTitle.isEmpty ? track.title : strippedTitle}');
    return queries;
  }

  Future<TrackPreview?> _matchYoutube(
    SpotifyTrackMetadata track, {
    Set<String> excludedIds = const {},
  }) async {
    final video = await _searchBestYoutubeVideo(
      track,
      excludedIds: excludedIds,
    );
    if (video == null) return null;
    return _previewFor(
      track,
      media: MediaLocator(
        type: SourceType.youtube,
        id: video.id.value,
        url: video.url,
      ),
      fallbackArtwork: video.thumbnails.highResUrl,
      fallbackDuration: video.duration,
    );
  }

  Future<Video?> _searchBestYoutubeVideo(
    SpotifyTrackMetadata track, {
    Set<String> excludedIds = const {},
  }) async {
    Object? firstError;
    StackTrace? firstStack;
    for (final query in _youtubeQueriesFor(track)) {
      try {
        await _paceSearch();
        final candidates = await _youtube.search(query, limit: 10);
        final selected = _matcher.best(
          track,
          candidates,
          excludedIds: excludedIds,
        );
        if (selected != null) return selected;
      } catch (error, stackTrace) {
        if (error is YouTubeFailure && error.botCheck) rethrow;
        firstError ??= error;
        firstStack ??= stackTrace;
      }
    }
    if (firstError != null) {
      Error.throwWithStackTrace(firstError, firstStack!);
    }
    return null;
  }

  Future<TrackPreview?> _matchSoundcloud(SpotifyTrackMetadata track) async {
    final selected = await _findSoundcloudCandidate(track);
    if (selected == null) return null;
    return _previewFor(
      track,
      media: MediaLocator(
        type: SourceType.soundcloud,
        id: selected.id,
        url: selected.originalUrl,
      ),
      fallbackArtwork: selected.artworkUrl,
      fallbackDuration: selected.duration,
    );
  }

  @override
  Future<TrackPreview?> findAlternateYoutube(
    Track track, {
    required Set<String> excludedVideoIds,
  }) async {
    final isEligible =
        track.source.type == SourceType.spotify ||
        track.source.type == SourceType.soundcloud;
    if (!isEligible || track.artists.isEmpty) return null;
    try {
      final video = await _searchBestYoutubeVideo(
        SpotifyTrackMetadata(
          id: track.id,
          title: track.title,
          artists: track.artists.map((artist) => artist.name).toList(),
          url: track.source.originalUrl,
          duration: track.duration,
        ),
        excludedIds: excludedVideoIds,
      );
      if (video == null) return null;
      return TrackPreview(
        id: video.id.value,
        title: track.title,
        artist: track.artists.map((artist) => artist.name).join(', '),
        artworkUrl: track.imageUrl ?? video.thumbnails.highResUrl,
        duration: track.duration > Duration.zero
            ? track.duration
            : video.duration,
        source: SourceType.youtube,
        originalUrl: video.url,
        urlFile: '',
      );
    } catch (_) {
      return null;
    }
  }

  @override
  Future<TrackPreview?> findFallback(Track track) {
    final isSpotifyYoutube =
        track.source.type == SourceType.spotify &&
        track.source.media?.type == SourceType.youtube;
    final isSoundcloud = track.source.type == SourceType.soundcloud;
    final isDirectYoutube = track.source.type == SourceType.youtube;
    if ((!isSpotifyYoutube && !isSoundcloud && !isDirectYoutube) ||
        track.duration <= Duration.zero ||
        track.artists.isEmpty) {
      return Future.value();
    }
    return _findSoundcloudCandidate(
      SpotifyTrackMetadata(
        id: track.id,
        title: track.title,
        artists: track.artists.map((artist) => artist.name).toList(),
        url: track.source.originalUrl,
        duration: track.duration,
      ),
      excludedIds: {if (track.source.type == SourceType.soundcloud) track.id},
    );
  }

  Future<TrackPreview?> _findSoundcloudCandidate(
    SpotifyTrackMetadata track, {
    Set<String> excludedIds = const {},
  }) async {
    final search = _soundcloudSearch;
    if (search == null || _soundcloud == null) return null;
    final queries = <String>[
      '${track.artists.join(' ')} ${track.title}'.trim(),
      if (track.artists.length > 1)
        '${track.artists.first} ${track.title}'.trim(),
    ];
    for (final query in queries) {
      if (query.isEmpty) continue;
      try {
        final candidates = await search(query);
        final soundcloudCandidates = candidates.where(
          (candidate) => candidate.source == SourceType.soundcloud,
        );
        final selected = _matcher.bestPreview(
          track,
          soundcloudCandidates,
          excludedIds: excludedIds,
        );
        if (selected != null && selected.source == SourceType.soundcloud) {
          return selected;
        }
      } catch (error, stackTrace) {
        await AppLogger.warning(
          'SoundCloud fallback search for a Spotify track failed.',
          operation: 'spotify.match_soundcloud',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
    return null;
  }

  Future<void> _paceSearch() async {
    final now = DateTime.now();
    final at = _nextSearchAt.isAfter(now) ? _nextSearchAt : now;
    _nextSearchAt = at.add(_searchSpacing);
    final wait = at.difference(now);
    if (wait > Duration.zero) await Future<void>.delayed(wait);
  }

  TrackPreview _previewFor(
    SpotifyTrackMetadata track, {
    required MediaLocator media,
    String? fallbackArtwork,
    Duration? fallbackDuration,
  }) => TrackPreview(
    id: track.id,
    title: track.title,
    artist: track.artists.isEmpty ? 'Unknown Artist' : track.artists.join(', '),
    artistId: track.artists.length == 1
        ? 'spotify:artist:${_slug(track.artists.first)}'
        : null,
    album: track.album,
    artworkUrl: track.artworkUrl ?? fallbackArtwork,
    duration: track.duration > Duration.zero
        ? track.duration
        : fallbackDuration,
    source: SourceType.spotify,
    originalUrl: track.url,
    year: track.year,
    urlFile: '',
    media: media,
  );

  static final _nextData = RegExp(
    r'<script id="__NEXT_DATA__"[^>]*>(.*?)</script>',
    dotAll: true,
  );

  Future<Map<String, dynamic>> _embedEntity(String type, String id) async {
    final response = await _retryPolicy.execute(
      () => _dio.get<String>('https://open.spotify.com/embed/$type/$id'),
    );
    return parseEmbedEntity(response.data ?? '', id);
  }

  /// Fallback to Spotify's public oEmbed endpoint if `/embed/track/<id>` served
  /// a client-only shell without `__NEXT_DATA__`.
  Future<SpotifyTrackMetadata?> _tryOembedTrack(String id, String url) async {
    try {
      final oembedUri = Uri.https('open.spotify.com', '/oembed', {'url': url});
      final response = await _dio.getUri<String>(oembedUri);
      final raw = jsonDecode(response.data ?? '');
      if (raw is! Map<String, dynamic>) return null;
      final title = _plainSpaces(raw['title']?.toString() ?? '').trim();
      if (title.isEmpty) return null;
      final author = _plainSpaces(raw['author_name']?.toString() ?? '').trim();
      final artists = author.isEmpty
          ? const <String>[]
          : author
                .split(',')
                .map((s) => s.trim())
                .where((s) => s.isNotEmpty)
                .toList();
      return SpotifyTrackMetadata(
        id: id,
        title: title,
        artists: artists,
        url: url,
        duration: Duration.zero,
        artworkUrl: raw['thumbnail_url'] as String?,
      );
    } catch (_) {
      return null;
    }
  }

  /// The embed is a Next.js page; its data sits in `__NEXT_DATA__`. A missing
  /// entity there is either a 404 page or a changed page format.
  static Map<String, dynamic> parseEmbedEntity(String html, String id) {
    final match = _nextData.firstMatch(html);
    if (match == null) throw const ParseFailure();
    final Object? data;
    try {
      data = jsonDecode(match.group(1)!);
    } on FormatException {
      throw const ParseFailure();
    }
    final pageProps = _map(_map(data)?['props'])?['pageProps'];
    if (_map(pageProps)?['status'] == 404) {
      throw NotFoundFailure('spotify', id);
    }
    final entity = _map(_map(_map(pageProps)?['state'])?['data'])?['entity'];
    if (entity is! Map<String, dynamic>) throw const ParseFailure();
    return entity;
  }

  static Map<String, dynamic>? _map(Object? value) =>
      value is Map<String, dynamic> ? value : null;

  static int? _durationMs(Map<String, dynamic> entity) {
    for (final key in ['duration', 'duration_ms', 'maxDuration']) {
      final raw = entity[key];
      if (raw is num && raw > 0) return raw.round();
    }
    return null;
  }

  SpotifyTrackMetadata _trackFromEntity(
    Map<String, dynamic> entity,
    String url,
  ) {
    final uri = entity['uri']?.toString() ?? '';
    final id =
        entity['id']?.toString() ??
        (uri.startsWith('spotify:track:')
            ? uri.substring('spotify:track:'.length)
            : null);
    final rawTitle = (entity['name'] ?? entity['title'])?.toString();
    final duration = _durationMs(entity);
    if (id == null ||
        id.isEmpty ||
        rawTitle == null ||
        duration == null ||
        duration <= 0) {
      throw const ParseFailure();
    }
    var artists = <String>[
      for (final artist
          in entity['artists'] is List ? entity['artists'] as List : const [])
        if (artist is Map)
          if ((artist['name'] ?? artist['title']) case final String label
              when label.trim().isNotEmpty)
            _plainSpaces(label).trim(),
    ];
    if (artists.isEmpty) {
      final subtitle = _plainSpaces(entity['subtitle']?.toString() ?? '');
      artists = subtitle
          .split(',')
          .map((name) => name.trim())
          .where((name) => name.isNotEmpty)
          .toList();
    }
    final title = _plainSpaces(rawTitle);
    final release = _map(entity['releaseDate'])?['isoString'] as String?;
    return SpotifyTrackMetadata(
      id: id,
      title: title,
      artists: artists,
      url: url,
      duration: Duration(milliseconds: duration),
      artworkUrl: _largestImage(entity) ?? _coverArt(entity),
      year: release == null ? null : int.tryParse(release.split('-').first),
    );
  }

  /// List items name their artists only as a joined `subtitle`.
  static SpotifyTrackMetadata? _trackFromListItem(
    Map<String, dynamic> item, {
    String? album,
    String? artworkUrl,
  }) {
    final uri = item['uri']?.toString() ?? '';
    final id = uri.startsWith('spotify:track:')
        ? uri.substring('spotify:track:'.length)
        : null;
    final title = item['title']?.toString();
    final duration = _durationMs(item);
    if (id == null || id.isEmpty || title == null || duration == null) {
      return null;
    }
    // Spotify joins artists with a comma and a no-break space (U+00A0); left
    // in, it ends up in the YouTube query and trips Google's abuse check.
    final subtitle = _plainSpaces(item['subtitle']?.toString() ?? '');
    return SpotifyTrackMetadata(
      id: id,
      title: _plainSpaces(title),
      artists: subtitle
          .split(',')
          .map((name) => name.trim())
          .where((name) => name.isNotEmpty)
          .toList(),
      url: _spotifyUrl('track', id),
      duration: Duration(milliseconds: duration),
      album: album,
      artworkUrl: artworkUrl,
    );
  }

  static String _plainSpaces(String value) =>
      value.replaceAll(RegExp(r'[\u00A0\u2007\u202F]'), ' ');

  static String? _coverArt(Map<String, dynamic> entity) {
    final sources = _map(entity['coverArt'])?['sources'];
    if (sources is! List) return null;
    String? best;
    var bestSize = -1;
    for (final source in sources) {
      if (source is! Map || source['url'] is! String) continue;
      final size = switch (source['width'] ?? source['maxWidth']) {
        final num n => n.round(),
        _ => 0,
      };
      if (size > bestSize) {
        best = source['url'] as String;
        bestSize = size;
      }
    }
    return best;
  }

  static String? _largestImage(Map<String, dynamic> entity) {
    final images = _map(entity['visualIdentity'])?['image'];
    if (images is! List) return null;
    String? best;
    var bestWidth = -1;
    for (final image in images) {
      if (image is! Map || image['url'] is! String) continue;
      final width = switch (image['maxWidth'] ?? image['width']) {
        final num n => n.round(),
        _ => 0,
      };
      if (width > bestWidth) {
        best = image['url'] as String;
        bestWidth = width;
      }
    }
    return best;
  }

  Future<({String type, String id, String url})> _parseInput(
    String input,
  ) async {
    final value = input.trim();
    if (value.startsWith('spotify:')) {
      final parts = value.split(':');
      if (parts.length == 5 && parts[1] == 'user' && parts[3] == 'playlist') {
        return (
          type: 'playlist',
          id: parts[4],
          url: _spotifyUrl('playlist', parts[4]),
        );
      }
      if (parts.length != 3) throw const ValidationFailure('spotifyUrl');
      return (
        type: parts[1],
        id: parts[2],
        url: _spotifyUrl(parts[1], parts[2]),
      );
    }
    var uri = Uri.parse(value);
    final host = uri.host.toLowerCase().replaceFirst('www.', '');
    if (_shortHosts.contains(host)) {
      uri = await _expandShortLink(uri);
    }
    var parts = uri.pathSegments.where((part) => part.isNotEmpty).toList();
    if (parts.firstOrNull?.startsWith('intl-') == true) {
      parts = parts.skip(1).toList();
    }
    // An embed link pasted as-is: /embed/<type>/<id>.
    if (parts.firstOrNull == 'embed') parts = parts.skip(1).toList();
    // Legacy user playlist URL: /user/<username>/playlist/<id>.
    if (parts.length >= 4 && parts[0] == 'user') {
      parts = parts.skip(2).toList();
    }
    if (parts.length < 2) throw const ValidationFailure('spotifyUrl');
    final type = parts[0];
    final id = parts[1];
    return (type: type, id: id, url: _spotifyUrl(type, id));
  }

  static final _openSpotifyUrl = RegExp(
    r'https://(?:open|play)\.spotify\.com/[A-Za-z0-9/_\-]+',
  );

  /// spotify.link / spotify.app.link / spoti.fi are Branch/short links: they
  /// answer with a plain redirect for some clients and with an HTML/JS page for
  /// others. Follow redirects by hand and fall back to the open.spotify.com
  /// link embedded in the page.
  Future<Uri> _expandShortLink(Uri uri) async {
    final options = Options(
      followRedirects: false,
      validateStatus: (status) => status != null && status < 400,
      responseType: ResponseType.plain,
      sendTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 10),
      headers: {'User-Agent': _browserUserAgent},
    );
    var current = uri;
    for (var hop = 0; hop < 8; hop++) {
      final host = current.host.toLowerCase().replaceFirst('www.', '');
      if (host == 'open.spotify.com' || host == 'play.spotify.com') {
        return current;
      }
      final response = await _retryPolicy.execute(
        () => _dio.getUri<String>(current, options: options),
      );
      final location = response.headers.value('location');
      if (location != null && location.isNotEmpty) {
        current = current.resolve(location);
        continue;
      }
      final body = (response.data ?? '').replaceAll(r'\/', '/');
      final embedded = _openSpotifyUrl.firstMatch(body);
      if (embedded != null) return Uri.parse(embedded.group(0)!);
      break;
    }
    throw const ValidationFailure('spotifyUrl');
  }

  @override
  Future<String> download(
    TrackPreview track, {
    OperationCancellation? cancellation,
  }) {
    final media = track.media;
    final source = switch (media?.type) {
      SourceType.youtube => _youtube,
      SourceType.soundcloud => _soundcloud,
      _ => null,
    };
    if (media == null || source == null) {
      throw const UnsupportedMediaFailure('Spotify audio');
    }
    return source.download(
      TrackPreview(
        id: media.id,
        title: track.title,
        artist: track.artist,
        source: media.type,
        originalUrl: media.url,
        urlFile: '',
      ),
      cancellation: cancellation,
    );
  }

  static String _spotifyUrl(String type, String id) =>
      'https://open.spotify.com/$type/$id';

  static String _slug(String value) =>
      value.trim().toLowerCase().replaceAll(RegExp(r'\s+'), '-');
}
