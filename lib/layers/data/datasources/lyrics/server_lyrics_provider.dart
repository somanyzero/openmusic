import 'package:owlsonic/core/network/owlsonic/auth_session.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_client.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/layers/domain/entities/playable_ref.dart';
import 'package:owlsonic/layers/domain/entities/track_lyrics.dart';
import 'package:owlsonic/layers/domain/repositories/lyrics_provider.dart';

/// Shared server lyrics cache backed by `/v1/lyrics/resolve` and
/// `/v1/lyrics/contribute`.
///
/// Checked before external providers (LRCLIB / NetEase / Lyrics.ovh) so once
/// any device or user resolves lyrics for an `AudioObject`, every other device
/// receives them immediately without external API calls.
class ServerLyricsProvider implements LyricsProvider {
  ServerLyricsProvider({
    required OwlSonicApiClient api,
    required AuthSession session,
  }) : _api = api,
       _session = session;

  final OwlSonicApiClient _api;
  final AuthSession _session;

  static final RegExp _uuidPattern = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
    caseSensitive: false,
  );

  @override
  LyricsSource get source => LyricsSource.cloudCache;

  ({String? trackId, String? assetId}) _idsFor(String rawId) {
    final ref = PlayableRef.parse(rawId);
    if (ref is SharedAssetRef && _uuidPattern.hasMatch(ref.id)) {
      return (trackId: null, assetId: ref.id);
    }
    if (_uuidPattern.hasMatch(rawId)) {
      return (trackId: rawId, assetId: null);
    }
    return (trackId: null, assetId: null);
  }

  @override
  Future<LyricsProviderResult> resolve(LyricsRequest request) async {
    if (!_session.isSignedIn) {
      return const LyricsProviderNotFound(details: 'cloud_signed_out');
    }
    final ids = _idsFor(request.trackId);
    if (ids.trackId == null && ids.assetId == null) {
      return const LyricsProviderNotFound(details: 'non_cloud_track_id');
    }
    try {
      final json = await _api.getJson(
        '/v1/lyrics/resolve',
        query: {
          if (ids.trackId != null) 'track_id': ids.trackId,
          if (ids.assetId != null) 'asset_id': ids.assetId,
        },
      );
      final isInstrumental = json['is_instrumental'] == true;
      final sourceId = json['source_id'] as String?;
      final matchConfidence = (json['match_confidence'] as num?)?.toDouble();
      final matchedTitle = json['matched_title'] as String?;
      final matchedArtist = json['matched_artist'] as String?;
      final matchedDurationMs = (json['matched_duration_ms'] as num?)?.toInt();
      if (isInstrumental) {
        return LyricsProviderInstrumental(
          sourceId: sourceId,
          matchConfidence: matchConfidence,
          matchedTitle: matchedTitle,
          matchedArtist: matchedArtist,
          matchedDurationMs: matchedDurationMs,
        );
      }
      final plainText = (json['plain_text'] as String?) ?? '';
      if (plainText.trim().isEmpty) {
        return const LyricsProviderNotFound(details: 'empty_cloud_lyrics');
      }
      return LyricsProviderFound(
        plainText: plainText,
        syncedText: json['synced_text'] as String?,
        language: json['language'] as String?,
        sourceId: sourceId,
        matchConfidence: matchConfidence,
        matchedTitle: matchedTitle,
        matchedArtist: matchedArtist,
        matchedDurationMs: matchedDurationMs,
      );
    } on OwlSonicApiException catch (error) {
      if (error.statusCode == 404 || error.statusCode == 401) {
        return const LyricsProviderNotFound();
      }
      // Never block external lyrics providers if the server cache is transient.
      return const LyricsProviderNotFound(details: 'cloud_cache_unavailable');
    } on Object {
      return const LyricsProviderNotFound(details: 'cloud_cache_error');
    }
  }

  /// Best-effort upload of newly resolved lyrics into the shared server cache.
  Future<void> contribute(TrackLyrics lyrics) async {
    if (!_session.isSignedIn || lyrics.source == LyricsSource.cloudCache) {
      return;
    }
    final ids = _idsFor(lyrics.trackId);
    if (ids.trackId == null && ids.assetId == null) return;
    if (!lyrics.isInstrumental && lyrics.plainText.trim().isEmpty) return;
    try {
      await _api.putJson(
        '/v1/lyrics/contribute',
        body: {
          if (ids.trackId != null) 'track_id': ids.trackId,
          if (ids.assetId != null) 'asset_id': ids.assetId,
          'plain_text': lyrics.plainText,
          if (lyrics.syncedText != null) 'synced_text': lyrics.syncedText,
          'is_instrumental': lyrics.isInstrumental,
          'source': lyrics.source.name,
          if (lyrics.sourceId != null) 'source_id': lyrics.sourceId,
          if (lyrics.language != null) 'language': lyrics.language,
          'content_hash': lyrics.contentHash,
          if (lyrics.matchConfidence != null)
            'match_confidence': lyrics.matchConfidence,
          if (lyrics.matchedTitle != null) 'matched_title': lyrics.matchedTitle,
          if (lyrics.matchedArtist != null)
            'matched_artist': lyrics.matchedArtist,
          if (lyrics.matchedDurationMs != null)
            'matched_duration_ms': lyrics.matchedDurationMs,
        },
      );
    } on Object {
      // Best-effort cache population; never fail local lyrics persistence.
    }
  }
}
