import 'dart:async';

import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/data/datasources/lyrics/catalog_metadata_canonicalizer.dart';
import 'package:owlsonic/layers/domain/entities/lyrics_resolution_state.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_lyrics.dart';
import 'package:owlsonic/layers/domain/repositories/lyrics_provider.dart';
import 'package:owlsonic/layers/domain/repositories/track_lyrics_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:owlsonic/layers/domain/services/lyrics_content_hasher.dart';
import 'lyrics_config.dart';

class LyricsResolver {
  LyricsResolver({
    required TrackRepository tracks,
    required TrackLyricsRepository lyrics,
    required List<LyricsProvider> providers,
    required LyricsConfig config,
    CatalogMetadataCanonicalizer? canonicalizer,
    Future<void> Function(TrackLyrics lyrics)? onLyricsResolved,
    DateTime Function()? now,
  }) : _tracks = tracks,
       _lyrics = lyrics,
       _providers = List.unmodifiable(providers),
       _config = config,
       _canonicalizer = canonicalizer,
       _onLyricsResolved = onLyricsResolved,
       _now = now ?? DateTime.now {
    if (_providers.isEmpty) throw ArgumentError.value(providers, 'providers');
  }

  final TrackRepository _tracks;
  final TrackLyricsRepository _lyrics;
  final List<LyricsProvider> _providers;
  final LyricsConfig _config;
  final CatalogMetadataCanonicalizer? _canonicalizer;
  final Future<void> Function(TrackLyrics lyrics)? _onLyricsResolved;
  final DateTime Function() _now;

  final Map<String, TrackLyrics?> _transientCache = {};

  /// Resolves lyrics in memory for virtual streaming tracks (Search, Discover,
  /// Album preview) that do not have a row in `track_table`.
  Future<TrackLyrics?> resolveTransient(
    Track track, {
    bool force = false,
  }) async {
    if (!force && _transientCache.containsKey(track.id)) {
      return _transientCache[track.id];
    }
    final remoteProviders = _providers
        .where(
          (p) =>
              p.source != LyricsSource.embedded &&
              p.source != LyricsSource.sidecarLrc,
        )
        .toList(growable: false);
    if (remoteProviders.isEmpty) return null;

    final primaryReq = _request(track);
    var outcome = await _probeProviders(remoteProviders, primaryReq);
    if (outcome.found == null &&
        outcome.instrumental == null &&
        _canonicalizer != null) {
      final canonicalReq = await _buildCanonicalRequest(primaryReq);
      if (canonicalReq != null) {
        outcome = await _probeProviders(remoteProviders, canonicalReq);
      }
    }

    TrackLyrics? built;
    final now = _now();
    if (outcome.found != null && outcome.source != null) {
      final found = outcome.found!;
      final plainText = LyricsContentHasher.canonicalize(found.plainText);
      if (plainText.isNotEmpty) {
        built = TrackLyrics(
          trackId: track.id,
          source: outcome.source!,
          sourceId: found.sourceId,
          plainText: plainText,
          syncedText: found.syncedText,
          language: found.language,
          contentHash: LyricsContentHasher.hash(plainText),
          matchConfidence: found.matchConfidence,
          matchedTitle: found.matchedTitle,
          matchedArtist: found.matchedArtist,
          matchedDurationMs: found.matchedDurationMs,
          fetchedAt: now,
          updatedAt: now,
        );
      }
    } else if (outcome.instrumental != null && outcome.source != null) {
      final inst = outcome.instrumental!;
      built = TrackLyrics(
        trackId: track.id,
        source: outcome.source!,
        sourceId: inst.sourceId,
        plainText: '',
        contentHash: LyricsContentHasher.hash(''),
        isInstrumental: true,
        matchConfidence: inst.matchConfidence,
        matchedTitle: inst.matchedTitle,
        matchedArtist: inst.matchedArtist,
        matchedDurationMs: inst.matchedDurationMs,
        fetchedAt: now,
        updatedAt: now,
      );
    }

    if (_transientCache.length >= 128) {
      _transientCache.remove(_transientCache.keys.first);
    }
    _transientCache[track.id] = built;
    return built;
  }

  Future<LyricsResolutionState> resolve(
    String trackId, {
    bool force = false,
  }) async {
    final track = await _tracks.getTrackById(trackId);
    if (track == null) {
      return _state(
        trackId: trackId,
        status: LyricsResolutionStatus.failed,
        failureCode: 'track_not_found',
      );
    }

    final cachedLyrics = await _lyrics.getForTrack(trackId);
    final cachedState = await _lyrics.getResolutionState(trackId);
    if (!force && _isValidCache(track, cachedLyrics, cachedState)) {
      return cachedState!;
    }

    final attemptCount = (cachedState?.attemptCount ?? 0) + 1;
    final startedAt = _now();
    await _lyrics.saveResolutionState(
      LyricsResolutionState(
        trackId: trackId,
        status: LyricsResolutionStatus.searching,
        metadataRevision: track.metadataRevision,
        attemptCount: attemptCount,
        lastAttemptAt: startedAt,
        updatedAt: startedAt,
      ),
    );

    final primaryRequest = _request(track);
    var outcome = await _probeProviders(_providers, primaryRequest);

    // Second pass with catalog-canonicalized metadata when uploader handles or
    // noisy YouTube/SoundCloud titles prevented a match on the first pass.
    if (outcome.found == null &&
        outcome.instrumental == null &&
        _canonicalizer != null) {
      final canonicalReq = await _buildCanonicalRequest(primaryRequest);
      if (canonicalReq != null) {
        final remoteProviders = _providers
            .where(
              (p) =>
                  p.source != LyricsSource.embedded &&
                  p.source != LyricsSource.sidecarLrc,
            )
            .toList(growable: false);
        if (remoteProviders.isNotEmpty) {
          final secondOutcome = await _probeProviders(
            remoteProviders,
            canonicalReq,
          );
          if (secondOutcome.found != null ||
              secondOutcome.instrumental != null) {
            outcome = secondOutcome;
          }
        }
      }
    }

    if (outcome.found != null && outcome.source != null) {
      return _persistFound(
        track,
        outcome.source!,
        outcome.found!,
        attemptCount,
        startedAt,
      );
    }
    if (outcome.instrumental != null && outcome.source != null) {
      return _persistInstrumental(
        track,
        outcome.source!,
        outcome.instrumental!,
        attemptCount,
        startedAt,
      );
    }

    if (outcome.ambiguous != null) {
      return _saveState(
        _state(
          trackId: trackId,
          status: LyricsResolutionStatus.ambiguous,
          source: outcome.ambiguousSource,
          metadataRevision: track.metadataRevision,
          attemptCount: attemptCount,
          lastAttemptAt: startedAt,
          failureCode: 'ambiguous_match',
        ),
      );
    }
    if (outcome.temporaryFailure != null) {
      final retryAt = _now().add(
        outcome.temporaryFailure!.retryAfter ?? _config.defaultRetryDelay,
      );
      return _saveState(
        _state(
          trackId: trackId,
          status: LyricsResolutionStatus.failed,
          source: outcome.temporarySource,
          metadataRevision: track.metadataRevision,
          attemptCount: attemptCount,
          lastAttemptAt: startedAt,
          retryAt: retryAt,
          failureCode: outcome.temporaryFailure!.code,
        ),
      );
    }
    if (outcome.permanentFailure != null) {
      return _saveState(
        _state(
          trackId: trackId,
          status: LyricsResolutionStatus.failed,
          source: outcome.permanentSource,
          metadataRevision: track.metadataRevision,
          attemptCount: attemptCount,
          lastAttemptAt: startedAt,
          failureCode: outcome.permanentFailure!.code,
        ),
      );
    }
    return _saveState(
      _state(
        trackId: trackId,
        status: LyricsResolutionStatus.notFound,
        metadataRevision: track.metadataRevision,
        attemptCount: attemptCount,
        lastAttemptAt: startedAt,
      ),
    );
  }

  Future<LyricsRequest?> _buildCanonicalRequest(LyricsRequest original) async {
    final canonical = await _canonicalizer?.resolve(
      title: original.title,
      artists: original.artists,
      duration: original.duration,
    );
    if (canonical == null) return null;
    final sameTitle =
        canonical.title.trim().toLowerCase() ==
        original.title.trim().toLowerCase();
    final sameArtist = original.artists.any(
      (a) => a.trim().toLowerCase() == canonical.artist.trim().toLowerCase(),
    );
    if (sameTitle && sameArtist) return null;
    return LyricsRequest(
      trackId: original.trackId,
      title: canonical.title,
      artists: [canonical.artist, ...original.artists],
      album: canonical.album ?? original.album,
      duration: original.duration,
      source: original.source,
    );
  }

  Future<_ProbeOutcome> _probeProviders(
    List<LyricsProvider> providers,
    LyricsRequest request,
  ) async {
    LyricsProviderAmbiguous? ambiguous;
    LyricsSource? ambiguousSource;
    LyricsProviderTemporaryFailure? temporaryFailure;
    LyricsSource? temporarySource;
    LyricsProviderPermanentFailure? permanentFailure;
    LyricsSource? permanentSource;

    for (final provider in providers) {
      final LyricsProviderResult result;
      try {
        result = await provider.resolve(request);
      } on ArgumentError catch (error) {
        if (error.name == 'plainText') {
          continue;
        }
        temporaryFailure = const LyricsProviderTemporaryFailure(
          code: 'unexpected_provider_failure',
        );
        temporarySource = provider.source;
        continue;
      } catch (error, stackTrace) {
        await AppLogger.captureException(
          error,
          stackTrace,
          operation: 'lyrics.provider.resolve',
        );
        temporaryFailure = const LyricsProviderTemporaryFailure(
          code: 'unexpected_provider_failure',
        );
        temporarySource = provider.source;
        continue;
      }
      switch (result) {
        case LyricsProviderFound():
          final canonicalPlain = LyricsContentHasher.canonicalize(
            result.plainText,
          ).replaceAll(RegExp(r'[\u200B-\u200D\uFEFF]'), '').trim();
          if (canonicalPlain.isEmpty) {
            continue;
          }
          return _ProbeOutcome(found: result, source: provider.source);
        case LyricsProviderInstrumental():
          return _ProbeOutcome(instrumental: result, source: provider.source);
        case LyricsProviderAmbiguous():
          ambiguous ??= result;
          ambiguousSource ??= provider.source;
        case LyricsProviderTemporaryFailure():
          temporaryFailure ??= result;
          temporarySource ??= provider.source;
        case LyricsProviderPermanentFailure(:final code):
          if (code == 'embedded_lyrics_empty' || code == 'empty_lyrics') {
            break;
          }
          permanentFailure ??= result;
          permanentSource ??= provider.source;
        case LyricsProviderNotFound():
          break;
      }
    }

    return _ProbeOutcome(
      ambiguous: ambiguous,
      ambiguousSource: ambiguousSource,
      temporaryFailure: temporaryFailure,
      temporarySource: temporarySource,
      permanentFailure: permanentFailure,
      permanentSource: permanentSource,
    );
  }

  bool _isValidCache(
    Track track,
    TrackLyrics? lyrics,
    LyricsResolutionState? state,
  ) {
    if (state == null || state.metadataRevision != track.metadataRevision) {
      return false;
    }
    if (state.status == LyricsResolutionStatus.found ||
        state.status == LyricsResolutionStatus.instrumental) {
      return lyrics != null;
    }
    if (state.status == LyricsResolutionStatus.notFound ||
        state.status == LyricsResolutionStatus.ambiguous) {
      return true;
    }
    if (state.status == LyricsResolutionStatus.failed) {
      return state.retryAt == null || state.retryAt!.isAfter(_now());
    }
    return false;
  }

  LyricsRequest _request(Track track) => LyricsRequest(
    trackId: track.id,
    title: track.title,
    artists: track.artists.map((artist) => artist.name).toList(),
    album: track.album,
    duration: track.duration == Duration.zero ? null : track.duration,
    filePath: track.filePath,
    originalFilePath: track.source.type == SourceType.localFile
        ? track.source.originalUrl
        : null,
    source: track.source.type,
  );

  Future<LyricsResolutionState> _persistFound(
    Track track,
    LyricsSource source,
    LyricsProviderFound result,
    int attemptCount,
    DateTime startedAt,
  ) async {
    final now = _now();
    final plainText = LyricsContentHasher.canonicalize(result.plainText);
    if (plainText.isEmpty) {
      return _saveState(
        _state(
          trackId: track.id,
          status: LyricsResolutionStatus.failed,
          source: source,
          metadataRevision: track.metadataRevision,
          attemptCount: attemptCount,
          lastAttemptAt: startedAt,
          failureCode: 'empty_lyrics',
        ),
      );
    }
    final saved = TrackLyrics(
      trackId: track.id,
      source: source,
      sourceId: result.sourceId,
      plainText: plainText,
      syncedText: result.syncedText,
      language: result.language,
      contentHash: LyricsContentHasher.hash(plainText),
      matchConfidence: result.matchConfidence,
      matchedTitle: result.matchedTitle,
      matchedArtist: result.matchedArtist,
      matchedDurationMs: result.matchedDurationMs,
      fetchedAt: now,
      updatedAt: now,
    );
    await _lyrics.save(saved);
    if (_onLyricsResolved != null && source != LyricsSource.cloudCache) {
      unawaited(_onLyricsResolved(saved));
    }
    final state = await _saveState(
      _state(
        trackId: track.id,
        status: LyricsResolutionStatus.found,
        source: source,
        metadataRevision: track.metadataRevision,
        attemptCount: attemptCount,
        lastAttemptAt: startedAt,
      ),
    );
    return state;
  }

  Future<LyricsResolutionState> _persistInstrumental(
    Track track,
    LyricsSource source,
    LyricsProviderInstrumental result,
    int attemptCount,
    DateTime startedAt,
  ) async {
    final now = _now();
    final saved = TrackLyrics(
      trackId: track.id,
      source: source,
      sourceId: result.sourceId,
      plainText: '',
      contentHash: LyricsContentHasher.hash(''),
      isInstrumental: true,
      matchConfidence: result.matchConfidence,
      matchedTitle: result.matchedTitle,
      matchedArtist: result.matchedArtist,
      matchedDurationMs: result.matchedDurationMs,
      fetchedAt: now,
      updatedAt: now,
    );
    await _lyrics.save(saved);
    if (_onLyricsResolved != null && source != LyricsSource.cloudCache) {
      unawaited(_onLyricsResolved(saved));
    }
    return _saveState(
      _state(
        trackId: track.id,
        status: LyricsResolutionStatus.instrumental,
        source: source,
        metadataRevision: track.metadataRevision,
        attemptCount: attemptCount,
        lastAttemptAt: startedAt,
      ),
    );
  }

  LyricsResolutionState _state({
    required String trackId,
    required LyricsResolutionStatus status,
    LyricsSource? source,
    int metadataRevision = 0,
    int attemptCount = 0,
    DateTime? lastAttemptAt,
    DateTime? retryAt,
    String? failureCode,
  }) => LyricsResolutionState(
    trackId: trackId,
    status: status,
    source: source,
    metadataRevision: metadataRevision,
    attemptCount: attemptCount,
    lastAttemptAt: lastAttemptAt,
    retryAt: retryAt,
    failureCode: failureCode,
    updatedAt: _now(),
  );

  Future<LyricsResolutionState> _saveState(LyricsResolutionState state) async {
    await _lyrics.saveResolutionState(state);
    return state;
  }
}

class _ProbeOutcome {
  const _ProbeOutcome({
    this.found,
    this.instrumental,
    this.source,
    this.ambiguous,
    this.ambiguousSource,
    this.temporaryFailure,
    this.temporarySource,
    this.permanentFailure,
    this.permanentSource,
  });

  final LyricsProviderFound? found;
  final LyricsProviderInstrumental? instrumental;
  final LyricsSource? source;
  final LyricsProviderAmbiguous? ambiguous;
  final LyricsSource? ambiguousSource;
  final LyricsProviderTemporaryFailure? temporaryFailure;
  final LyricsSource? temporarySource;
  final LyricsProviderPermanentFailure? permanentFailure;
  final LyricsSource? permanentSource;
}
