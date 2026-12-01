import 'dart:math' as math;

import 'package:equatable/equatable.dart';

import 'package:owlsonic/layers/domain/repositories/lyrics_provider.dart';

class LyricsSearchCandidate extends Equatable {
  const LyricsSearchCandidate({required this.title, required this.artist});

  final String title;
  final String artist;

  @override
  List<Object> get props => [title, artist];
}

class LyricsTrackCandidate extends Equatable {
  const LyricsTrackCandidate({
    required this.sourceId,
    required this.title,
    required this.artist,
    this.album,
    this.duration,
  });

  final String sourceId;
  final String title;
  final String artist;
  final String? album;
  final Duration? duration;

  @override
  List<Object?> get props => [sourceId, title, artist, album, duration];
}

enum LyricsMatchDisposition { accepted, ambiguous, noMatch }

class LyricsTrackMatch extends Equatable {
  const LyricsTrackMatch({
    required this.disposition,
    this.candidate,
    this.confidence = 0,
    this.titleSimilarity = 0,
    this.artistSimilarity = 0,
    this.durationDelta,
  });

  final LyricsMatchDisposition disposition;
  final LyricsTrackCandidate? candidate;
  final double confidence;
  final double titleSimilarity;
  final double artistSimilarity;
  final Duration? durationDelta;

  @override
  List<Object?> get props => [
    disposition,
    candidate,
    confidence,
    titleSimilarity,
    artistSimilarity,
    durationDelta,
  ];
}

class LyricsTrackMatcher {
  const LyricsTrackMatcher();

  static final RegExp _technicalSuffix = RegExp(
    r'\s*[\(\[]\s*(?:official(?:\s+music)?\s+(?:audio|video|visualizer|lyric\s+video)|official\s+lyrics?|lyric\s+video|music\s+video|visualizer|audio|hd|hq|4k|free\s+download)\s*[\)\]]\s*',
    caseSensitive: false,
  );
  static final RegExp _artistTitle = RegExp(r'^(.+?)\s+[-–—]\s+(.+)$');

  static final RegExp _titleSuffixPattern = RegExp(
    r'^(?:'
    r'(?:(?:\d{4}|digital|anniversary|deluxe|special|expanded|uk|us|radio|club|extended|original|acoustic|live|single|album|explicit|clean|mono|stereo|instrumental|demo|vocal|dub)\s+){0,2}'
    r'(?:remaster(?:ed)?|remix|mix|edit|version|edition|re-recorded|mono|stereo|acoustic|instrumental|karaoke|demo|deluxe|bonus\s+track|slowed(?:\s*\+\s*reverb|\s+and\s+reverb)?|reverb|sped\s+up|nightcore|soundtrack|ost)\b.*|'
    r'live(?:\b|[\s,:-]).*|'
    r'(?:feat\.?|ft\.?|featuring)\s+.+|'
    r'(?:part|pt\.?|act|chapter|vol\.?)\s+[0-9ivxlcdm]+\b.*|'
    r'from\s+["\x27].+|'
    r'(?:19|20)\d{2}'
    r')$',
    caseSensitive: false,
  );

  static final RegExp _benignDashSuffix = RegExp(
    r'\s+[-–—]\s+(?:(?:\d{4}\s+)?(?:digital\s+)?remaster(?:ed)?(?:\s+\d{4})?|(?:single|album|explicit|clean|deluxe|radio)\s+version|explicit|clean)$',
    caseSensitive: false,
  );

  static final RegExp _benignInnerBracket = RegExp(
    r'\s*[\(\[]\s*(?:'
    r'(?:\d{4}\s+)?(?:digital\s+)?remaster(?:ed)?(?:\s+\d{4})?|'
    r'(?:single|album|explicit|clean|deluxe|standard|bonus)\s+(?:version|edition|track)|'
    r'explicit|clean|dirty|'
    r'(?:feat\.?|ft\.?|featuring|with|prod\.?(?:\s+by)?)\s+[^\)\]\(\[]+'
    r')\s*[\)\]]\s*',
    caseSensitive: false,
  );

  static final RegExp _trailingFeatPattern = RegExp(
    r'\s+(?:feat\.?|ft\.?|featuring|prod\.?(?:\s+by)?)\s+.+$',
    caseSensitive: false,
  );

  /// Known official channel / label monikers that upload tracks without putting
  /// the recording artist's canonical name in the channel title.
  static const Map<String, List<String>> _channelArtistAliases = {
    'blonded': ['Frank Ocean'],
    'frank ocean': ['blonded'],
    'ye': ['Kanye West', '¥\$'],
    'kanye west': ['Ye', '¥\$'],
    'xo': ['The Weeknd'],
    'cactus jack': ['Travis Scott'],
    'awge': ['A\$AP Rocky', 'ASAP Rocky'],
    'opium': ['Playboi Carti'],
    'ovosound': ['Drake'],
    'ovo sound': ['Drake'],
    'pgLang': ['Kendrick Lamar'],
    'pglang': ['Kendrick Lamar'],
  };

  static const Set<String> _distinctVariantTokens = {
    'live',
    'remix',
    'slowed',
    'reverb',
    'sped',
    'nightcore',
    'acoustic',
    'instrumental',
    'karaoke',
    'demo',
    'cover',
  };

  LyricsSearchCandidate buildSearchCandidate(LyricsRequest request) {
    final cleanedTitle = cleanupTitle(request.title);
    final rawArtist = request.artists
        .map((artist) => artist.trim())
        .firstWhere(
          (artist) => artist.isNotEmpty && !_isUnknownArtist(artist),
          orElse: () => '',
        );
    final knownArtist = cleanArtistName(rawArtist);

    final split = _artistTitle.firstMatch(cleanedTitle);
    if (split != null) {
      final left = cleanArtistName(split.group(1)!.trim());
      final right = _stripProducerBracketForEmbeddedTitle(
        split.group(2)!.trim(),
        rawArtist,
      );
      if (left.isNotEmpty && right.isNotEmpty && !_isTitleSuffix(right)) {
        if (knownArtist.isEmpty) {
          return LyricsSearchCandidate(artist: left, title: right);
        }
        final leftCredits = _expandArtistCredits(left);
        final leftMatchesKnownArtist = request.artists.any((artist) {
          final clean = cleanArtistName(artist);
          if (clean.isEmpty) return false;
          return _similarity(left, clean) >= 0.85 ||
              leftCredits.any((credit) => _similarity(credit, clean) >= 0.88);
        });
        if (leftMatchesKnownArtist) {
          return LyricsSearchCandidate(artist: knownArtist, title: right);
        }
        if (_shouldExtractEmbeddedArtist(request, rawArtist)) {
          return LyricsSearchCandidate(artist: left, title: right);
        }
      }
    }

    final resolvedArtist = _preferredSearchArtist(knownArtist);
    final strippedTitle = _stripBenignForSearch(cleanedTitle);
    return LyricsSearchCandidate(
      title: strippedTitle.isNotEmpty ? strippedTitle : cleanedTitle,
      artist: resolvedArtist,
    );
  }

  /// Cleans channel suffixes (`- Topic`, `VEVO`, `@handle`).
  static String cleanArtistName(String value) {
    var result = value.trim();
    if (result.startsWith('@') && result.length > 1) {
      result = result.substring(1).trim();
    }
    result = result
        .replaceFirst(RegExp(r'\s+-\s+topic$', caseSensitive: false), '')
        .replaceFirst(RegExp(r'\s+official$', caseSensitive: false), '')
        .trim();
    if (result.length > 4 &&
        result.toLowerCase().endsWith('vevo') &&
        !result.contains(' ')) {
      result = result.substring(0, result.length - 4).trim();
    }
    return result;
  }

  static const Map<String, String> _pureChannelMonikers = {
    'blonded': 'Frank Ocean',
    'xo': 'The Weeknd',
    'cactus jack': 'Travis Scott',
    'awge': 'A\$AP Rocky',
    'opium': 'Playboi Carti',
    'ovosound': 'Drake',
    'ovo sound': 'Drake',
    'pglang': 'Kendrick Lamar',
  };

  /// Cleans channel suffixes (`@handle`, `- Topic`, `VEVO`) and maps known
  /// official label/channel upload handles (`blonded` -> `Frank Ocean`, etc.).
  static String canonicalizeChannelArtist(String value) {
    final cleaned = cleanArtistName(value);
    return _preferredSearchArtist(cleaned);
  }

  static String _preferredSearchArtist(String artist) {
    final lower = artist.trim().toLowerCase();
    return _pureChannelMonikers[lower] ?? artist;
  }

  String cleanupTitle(String value) {
    var cur = value;
    while (true) {
      final next = cur.replaceAll(_technicalSuffix, ' ');
      if (next == cur) break;
      cur = next;
    }
    return cur.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  /// Strips nested benign edition/explicit/feat tags for search queries while
  /// preserving distinct musical variants (`Remix`, `Slowed + Reverb`, `Live`, etc.).
  String stripBenignTitleNoise(String value) => _stripBenignEdition(value);

  static String _stripBenignForSearch(String cleanedTitle) {
    if (_hasDistinctVariant(cleanedTitle)) return cleanedTitle;
    final stripped = _stripBenignEdition(cleanedTitle);
    return stripped.isEmpty ? cleanedTitle : stripped;
  }

  static String _stripProducerBracketForEmbeddedTitle(
    String rightTitle,
    String rawUploader,
  ) {
    var res = _stripBenignEdition(rightTitle);
    // SoundCloud pattern: `AQUAKEY - ALONE (glorykeyz & aquagwap)` uploaded by `@aquagwap`.
    final cleanUploader = cleanArtistName(rawUploader).toLowerCase();
    if (cleanUploader.length >= 3) {
      final trailingParen = RegExp(r'\s*[\(\[]([^\)\]]+)[\)\]]\s*$');
      final m = trailingParen.firstMatch(res);
      if (m != null) {
        final inside = m.group(1)!.toLowerCase();
        if (!_hasDistinctVariant(inside) && inside.contains(cleanUploader)) {
          final candidate = res.substring(0, m.start).trim();
          if (candidate.isNotEmpty) res = candidate;
        }
      }
    }
    return res.isEmpty ? rightTitle : res;
  }

  LyricsTrackMatch match(
    LyricsRequest request,
    Iterable<LyricsTrackCandidate> candidates,
  ) {
    final scored =
        candidates.map((candidate) => _score(request, candidate)).toList()
          ..sort((left, right) {
            final byConfidence = right.confidence.compareTo(left.confidence);
            if (byConfidence != 0) return byConfidence;
            if (left.usedEditionFallback != right.usedEditionFallback) {
              return left.usedEditionFallback ? 1 : -1;
            }
            return 0;
          });
    if (scored.isEmpty) {
      return const LyricsTrackMatch(
        disposition: LyricsMatchDisposition.noMatch,
      );
    }

    final best = scored.first;
    if (!best.isPlausible) {
      return const LyricsTrackMatch(
        disposition: LyricsMatchDisposition.noMatch,
      );
    }
    final second = scored.length > 1 ? scored[1] : null;
    final sameRecording =
        second != null &&
        _similarity(
              _stripBenignEdition(cleanupTitle(best.candidate.title)),
              _stripBenignEdition(cleanupTitle(second.candidate.title)),
            ) >=
            0.96 &&
        _similarity(
              cleanArtistName(best.candidate.artist),
              cleanArtistName(second.candidate.artist),
            ) >=
            0.92;
    final hasCloseCompetitor =
        second != null &&
        !sameRecording &&
        second.isPlausible &&
        best.usedEditionFallback == second.usedEditionFallback &&
        best.confidence - second.confidence <= 0.03;
    final disposition = best.isHighConfidence && !hasCloseCompetitor
        ? LyricsMatchDisposition.accepted
        : LyricsMatchDisposition.ambiguous;
    return LyricsTrackMatch(
      disposition: disposition,
      candidate: best.candidate,
      confidence: best.confidence,
      titleSimilarity: best.titleSimilarity,
      artistSimilarity: best.artistSimilarity,
      durationDelta: best.durationDelta,
    );
  }

  _ScoredCandidate _score(
    LyricsRequest request,
    LyricsTrackCandidate candidate,
  ) {
    final search = buildSearchCandidate(request);
    final rawCleanedRequestTitle = cleanupTitle(request.title);
    final cleanedCandidateTitle = cleanupTitle(candidate.title);
    final hasVariantMismatch = _hasVariantMismatch(
      rawCleanedRequestTitle,
      cleanedCandidateTitle,
    );

    final directTitleSimilarity = _similarity(
      _canonicalizeRemasterPhrasing(search.title),
      _canonicalizeRemasterPhrasing(cleanedCandidateTitle),
    );
    var titleSimilarity = directTitleSimilarity;
    var usedEditionFallback = false;

    if (!hasVariantMismatch && titleSimilarity < 0.99) {
      final strippedRequest = _stripBenignEdition(search.title);
      final strippedCandidate = _stripBenignEdition(cleanedCandidateTitle);
      if (strippedRequest.isNotEmpty && strippedCandidate.isNotEmpty) {
        final changed =
            strippedRequest != rawCleanedRequestTitle ||
            strippedCandidate != cleanedCandidateTitle;
        final editionSim =
            _similarity(strippedRequest, strippedCandidate) *
            (changed ? 0.995 : 1.0);
        if (editionSim > titleSimilarity) {
          titleSimilarity = editionSim;
          usedEditionFallback = changed;
        }
      }
    }

    final artistInputs = <String>{
      search.artist,
      for (final artist in request.artists)
        if (!_isUnknownArtist(artist)) ...[
          artist.trim(),
          cleanArtistName(artist),
          ...?_channelArtistAliases[cleanArtistName(artist).toLowerCase()],
        ],
    }.where((artist) => artist.trim().isNotEmpty).toList();

    final candidateArtists = _expandArtistCredits(candidate.artist);
    var artistSimilarity = 0.0;
    for (final reqArtist in artistInputs) {
      for (final reqExpanded in _expandArtistCredits(reqArtist)) {
        for (final candArtist in candidateArtists) {
          artistSimilarity = math.max(
            artistSimilarity,
            _similarity(reqExpanded, candArtist),
          );
        }
      }
    }

    final requestDuration = _usableDuration(request.duration);
    final candidateDuration = _usableDuration(candidate.duration);
    final hasDuration = requestDuration != null && candidateDuration != null;
    final durationDelta = hasDuration
        ? Duration(
            milliseconds:
                (requestDuration.inMilliseconds -
                        candidateDuration.inMilliseconds)
                    .abs(),
          )
        : null;
    final durationTolerance = requestDuration == null
        ? null
        : math.max(5000, (requestDuration.inMilliseconds * 0.03).round());
    final hardDurationLimit = requestDuration == null
        ? null
        : math.max(14000, (requestDuration.inMilliseconds * 0.07).round());
    final durationSimilarity = durationDelta == null || requestDuration == null
        ? 0.0
        : (1 -
                  durationDelta.inMilliseconds /
                      math.max(15000, requestDuration.inMilliseconds * 0.08))
              .clamp(0.0, 1.0)
              .toDouble();
    final confidence = hasDuration
        ? 0.55 * titleSimilarity +
              0.30 * artistSimilarity +
              0.15 * durationSimilarity
        : 0.65 * titleSimilarity + 0.35 * artistSimilarity;
    final durationPlausible =
        durationDelta == null ||
        durationDelta.inMilliseconds <= hardDurationLimit!;
    final durationStrict =
        durationDelta != null &&
        durationDelta.inMilliseconds <= durationTolerance!;
    final plausible =
        titleSimilarity >= 0.82 &&
        artistSimilarity >= 0.78 &&
        durationPlausible;
    final highConfidence =
        plausible &&
        !hasVariantMismatch &&
        titleSimilarity >= 0.94 &&
        artistSimilarity >= 0.92 &&
        (hasDuration
            ? durationStrict && confidence >= 0.93
            : titleSimilarity >= 0.98 && artistSimilarity >= 0.95);
    return _ScoredCandidate(
      candidate: candidate,
      confidence: confidence,
      titleSimilarity: titleSimilarity,
      artistSimilarity: artistSimilarity,
      durationDelta: durationDelta,
      isPlausible: plausible,
      isHighConfidence: highConfidence,
      usedEditionFallback: usedEditionFallback,
    );
  }

  static List<String> _expandArtistCredits(String raw) {
    final cleaned = cleanArtistName(raw);
    if (cleaned.isEmpty) return const [];
    final results = <String>{cleaned};
    final aliases = _channelArtistAliases[cleaned.toLowerCase()];
    if (aliases != null) results.addAll(aliases);
    for (final part in cleaned.split(
      RegExp(
        r'\s*(?:,|&|\bx\b|\bfeat\.?|\bft\.?|\bfeaturing|\bwith)\s*',
        caseSensitive: false,
      ),
    )) {
      final p = cleanArtistName(part);
      if (p.length >= 2) {
        results.add(p);
        final pAliases = _channelArtistAliases[p.toLowerCase()];
        if (pAliases != null) results.addAll(pAliases);
      }
    }
    return results.toList(growable: false);
  }

  static bool _isTitleSuffix(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty || trimmed.contains(' - ')) return false;
    return _titleSuffixPattern.hasMatch(trimmed);
  }

  static bool _shouldExtractEmbeddedArtist(
    LyricsRequest request,
    String rawArtist,
  ) {
    if (_technicalSuffix.hasMatch(request.title)) return true;
    final trimmed = rawArtist.trim();
    final lower = trimmed.toLowerCase();
    return trimmed.startsWith('@') ||
        lower.contains('uploader') ||
        lower.endsWith(' - topic') ||
        lower.endsWith('vevo') ||
        lower.contains('records') ||
        lower.contains('music');
  }

  static String _canonicalizeRemasterPhrasing(String value) => value
      .replaceAllMapped(
        RegExp(
          r'\b((?:19|20)\d{2})\s+(?:digital\s+)?remaster(?:ed)?\b',
          caseSensitive: false,
        ),
        (match) => 'remastered ${match.group(1)}',
      )
      .replaceAll(
        RegExp(r'\bdigital\s+remaster(?:ed)?\b', caseSensitive: false),
        'remastered',
      )
      .replaceAll(RegExp(r'\bremaster\b', caseSensitive: false), 'remastered');

  /// Recursively peels nested benign parenthetical/bracketed suffixes such as
  /// `(Album Version (Explicit))`, `(feat. LILDRUGHILL)`, `(prod. by ...)`,
  /// while leaving distinct variants (`(Club Remix)`, `(Slowed + Reverb)`) intact.
  static String _stripBenignEdition(String value) {
    var result = value.trim();
    for (var i = 0; i < 6; i++) {
      var next = result.replaceAll(_benignInnerBracket, ' ');
      next = next.replaceFirst(_benignDashSuffix, '');
      next = next.replaceFirst(_trailingFeatPattern, '');
      next = next.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (next == result || next.isEmpty) break;
      result = next;
    }
    return result;
  }

  static bool _hasDistinctVariant(String value) =>
      _normalize(value).split(' ').any(_distinctVariantTokens.contains);

  static bool _hasVariantMismatch(String left, String right) {
    final leftVariants = _normalize(
      left,
    ).split(' ').where(_distinctVariantTokens.contains).toSet();
    final rightVariants = _normalize(
      right,
    ).split(' ').where(_distinctVariantTokens.contains).toSet();
    return leftVariants.length != rightVariants.length ||
        !leftVariants.containsAll(rightVariants);
  }

  static Duration? _usableDuration(Duration? value) =>
      value == null || value == Duration.zero ? null : value;

  static bool _isUnknownArtist(String artist) {
    final value = artist.trim().toLowerCase();
    return value == 'unknown artist' || value == 'unknown';
  }

  static double _similarity(String left, String right) {
    final a = _normalize(left);
    final b = _normalize(right);
    if (a.isEmpty || b.isEmpty) return 0;
    if (a == b) return 1;
    final distance = _levenshtein(a, b);
    return (1 - distance / math.max(a.length, b.length))
        .clamp(0.0, 1.0)
        .toDouble();
  }

  static String _normalize(String value) => value
      .toLowerCase()
      .replaceAll('ё', 'е')
      .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  static int _levenshtein(String left, String right) {
    var previous = List<int>.generate(right.length + 1, (index) => index);
    for (var leftIndex = 0; leftIndex < left.length; leftIndex++) {
      final current = List<int>.filled(right.length + 1, 0);
      current[0] = leftIndex + 1;
      for (var rightIndex = 0; rightIndex < right.length; rightIndex++) {
        final substitution =
            previous[rightIndex] +
            (left.codeUnitAt(leftIndex) == right.codeUnitAt(rightIndex)
                ? 0
                : 1);
        current[rightIndex + 1] = math.min(
          math.min(current[rightIndex] + 1, previous[rightIndex + 1] + 1),
          substitution,
        );
      }
      previous = current;
    }
    return previous.last;
  }
}

class _ScoredCandidate {
  const _ScoredCandidate({
    required this.candidate,
    required this.confidence,
    required this.titleSimilarity,
    required this.artistSimilarity,
    required this.durationDelta,
    required this.isPlausible,
    required this.isHighConfidence,
    this.usedEditionFallback = false,
  });

  final LyricsTrackCandidate candidate;
  final double confidence;
  final double titleSimilarity;
  final double artistSimilarity;
  final Duration? durationDelta;
  final bool isPlausible;
  final bool isHighConfidence;
  final bool usedEditionFallback;
}
