import 'package:dio/dio.dart';
import 'package:owlsonic/core/network/owlsonic/client_capabilities.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_client.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/layers/data/datasources/remote/owlsonic/owlsonic2_json.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/layers/domain/repositories/owlsonic2_ports.dart';

/// Thin typed client for the OwlSonic 2.0 routes of the pinned contract
/// (docs/contract/openapi.2.0.json). Every route is gated by a server flag;
/// callers consult [ServerCapabilities] first. No signed URL is logged here.
class OwlSonic2Api implements OwlSonic2ClientPort {
  OwlSonic2Api(this._client);

  final OwlSonicApiClient _client;

  static String _seg(String id) => Uri.encodeComponent(id);

  // ── Capabilities ──────────────────────────────────────────────────────

  /// `404` means every 2.0 feature is off on this server.
  Future<ServerCapabilities> capabilities() async {
    try {
      return OwlSonic2Json.capabilities(
        await _client.getJson('/v1/capabilities'),
      );
    } on OwlSonicApiException catch (error) {
      if (error.statusCode == 404) return const ServerCapabilities.off();
      rethrow;
    }
  }

  // ── Shared playback ───────────────────────────────────────────────────

  @override
  Future<ResolveResult> resolve({
    required String provider,
    required String providerTrackId,
    String? catalogTrackId,
    List<String>? supportedContainers,
    CancelToken? cancelToken,
  }) async => OwlSonic2Json.resolve(
    await _client.postJson(
      '/v1/playback/resolve',
      body: {
        'provider': provider,
        'provider_track_id': providerTrackId,
        'catalog_track_id': ?catalogTrackId,
        if (supportedContainers != null)
          'client': {'supported_containers': supportedContainers},
      },
      cancelToken: cancelToken,
    ),
  );

  /// `POST /v1/playback/assets/{asset_id}/resolve`: a shared asset by the id
  /// Home and Wave return, so it plays without being saved. A private Cloud
  /// Track id is never an asset id; the server answers it as NOT_FOUND.
  Future<ResolveResult> resolveAsset(
    String assetId, {
    List<String>? supportedContainers,
    CancelToken? cancelToken,
  }) async => OwlSonic2Json.resolve(
    await _client.postJson(
      '/v1/playback/assets/${_seg(assetId)}/resolve',
      body: {
        if (supportedContainers != null)
          'client': {'supported_containers': supportedContainers},
      },
      cancelToken: cancelToken,
    ),
  );

  Future<List<AvailabilityEntry>> availability(
    List<({String provider, String providerTrackId})> refs,
  ) async {
    if (refs.isEmpty || refs.length > 50) {
      throw ArgumentError.value(refs.length, 'refs', '1..50 items');
    }
    return OwlSonic2Json.availability(
      await _client.postJson(
        '/v1/playback/availability',
        body: {
          'items': [
            for (final r in refs)
              {'provider': r.provider, 'provider_track_id': r.providerTrackId},
          ],
        },
      ),
    );
  }

  Future<void> report(String assetId, PlaybackReportReason reason) =>
      _client.send(
        'POST',
        '/v1/playback/report',
        body: {
          'asset_id': assetId,
          'reason': switch (reason) {
            PlaybackReportReason.wrongAudio => 'WRONG_AUDIO',
            PlaybackReportReason.playbackFailed => 'PLAYBACK_FAILED',
            PlaybackReportReason.corrupt => 'CORRUPT',
            PlaybackReportReason.other => 'OTHER',
          },
        },
      );

  // ── Sharing ───────────────────────────────────────────────────────────

  Future<SharingState> sharing() async =>
      OwlSonic2Json.sharing(await _client.getJson('/v1/me/sharing'));

  Future<SharingState> setSharing({
    required bool contribute,
    required int consentVersion,
  }) async => OwlSonic2Json.sharing(
    await _client.putJson(
      '/v1/me/sharing',
      body: {
        'contribute_shared_audio': contribute,
        'consent_version': consentVersion,
      },
    ),
  );

  // ── Audio ingestion ───────────────────────────────────────────────────

  Future<IngestionView> createIngestion({
    required String idempotencyKey,
    required String sourceSha256,
    required int sizeBytes,
    required IngestionClaim claim,
    String? title,
    String? artist,
    int? durationMs,
  }) async => OwlSonic2Json.ingestion(
    await _client.postJson(
      '/v1/audio-ingestions',
      headers: {'Idempotency-Key': idempotencyKey},
      body: {
        'purpose': 'shared_candidate',
        'source_sha256': sourceSha256,
        'size_bytes': sizeBytes,
        'claim': {
          'provider': claim.provider,
          'provider_track_id': claim.providerTrackId,
          'catalog_track_id': ?claim.catalogTrackId,
        },
        if (title != null || artist != null || durationMs != null)
          'hints': {
            'title': ?title,
            'artist': ?artist,
            'duration_ms': ?durationMs,
          },
      },
    ),
  );

  Future<IngestionView> ingestion(String id) async => OwlSonic2Json.ingestion(
    await _client.getJson('/v1/audio-ingestions/${_seg(id)}'),
  );

  Future<IngestionPage> ingestions({
    IngestionServerState? state,
    int limit = 20,
    String? cursor,
  }) async => OwlSonic2Json.ingestionPage(
    await _client.getJson(
      '/v1/audio-ingestions',
      query: {'state': state?.name, 'limit': limit, 'cursor': cursor},
    ),
  );

  /// Uploads exactly [length] bytes of the file the ingestion was declared
  /// for. Retrying after success is a no-op on the server. Processing is
  /// asynchronous: poll [ingestion] afterwards.
  Future<IngestionView> uploadIngestionContent(
    String id, {
    required Stream<List<int>> Function() openStream,
    required int length,
    void Function(int sent, int total)? onProgress,
    CancelToken? cancelToken,
  }) async => OwlSonic2Json.ingestion(
    await _client.putOctetStream(
      '/v1/audio-ingestions/${_seg(id)}/content',
      openStream: openStream,
      length: length,
      onSendProgress: onProgress,
      cancelToken: cancelToken,
    ),
  );

  Future<IngestionView> finalizeIngestion(String id) async =>
      OwlSonic2Json.ingestion(
        await _client.postJson(
          '/v1/audio-ingestions/${_seg(id)}/finalize',
          body: const <String, Object?>{},
        ),
      );

  Future<void> cancelIngestion(String id) =>
      _client.send('DELETE', '/v1/audio-ingestions/${_seg(id)}');

  // ── Unified library ───────────────────────────────────────────────────

  Future<ExternalItem> upsertExternal({
    required String provider,
    required String providerTrackId,
    required String title,
    String? artistName,
    String? albumTitle,
    int? durationMs,
    String? artworkUrl,
  }) async => OwlSonic2Json.externalItem(
    await _client.postJson(
      '/v1/library/external',
      body: {
        'provider': provider,
        'provider_track_id': providerTrackId,
        'title': title,
        'artist_name': ?artistName,
        'album_title': ?albumTitle,
        'duration_ms': ?durationMs,
        'artwork_url': ?artworkUrl,
      },
    ),
  );

  Future<ExternalPage> externalItems({int limit = 50, String? cursor}) async =>
      OwlSonic2Json.externalPage(
        await _client.getJson(
          '/v1/library/external',
          query: {'limit': limit, 'cursor': cursor},
        ),
      );

  Future<ExternalItem> externalItem(String id) async =>
      OwlSonic2Json.externalItem(
        await _client.getJson('/v1/library/external/${_seg(id)}'),
      );

  Future<ExternalItem> setExternalFavorite(String id, bool favorite) async =>
      OwlSonic2Json.externalItem(
        await _client.patchJson(
          '/v1/library/external/${_seg(id)}',
          body: {'favorite': favorite},
        ),
      );

  Future<void> deleteExternal(String id) =>
      _client.send('DELETE', '/v1/library/external/${_seg(id)}');

  Future<PlaylistRefEntry> addExternalToPlaylist(
    String playlistId, {
    required String entryId,
    required String externalItemId,
    int? index,
    ClientCapabilities capabilities = const ClientCapabilities(),
  }) async => OwlSonic2Json.playlistRefEntry(
    await _client.postJson(
      '/v1/playlists/${_seg(playlistId)}/external-items',
      headers: capabilities.headers,
      body: {
        'id': entryId,
        'external_item_id': externalItemId,
        'index': ?index,
      },
    ),
  );

  Future<PlaylistRefs> playlistRefs(String playlistId) async =>
      OwlSonic2Json.playlistRefs(
        await _client.getJson('/v1/playlists/${_seg(playlistId)}/refs'),
      );

  Future<ExternalPlayEventsResult> reportExternalPlays(
    List<ExternalPlayEvent> events,
  ) async => OwlSonic2Json.playEvents(
    await _client.postJson(
      '/v1/history/external-events',
      body: {
        'events': [
          for (final e in events)
            {
              'id': e.id,
              'external_item_id': e.externalItemId,
              'played_at': e.playedAt.toUtc().toIso8601String(),
              'listened_ms': e.listenedMs,
            },
        ],
      },
    ),
  );

  // ── Progress ──────────────────────────────────────────────────────────

  Future<ProgressResult> putProgress({
    required ItemRef ref,
    required int positionMs,
    int? durationMs,
    required DateTime clientUpdatedAt,
  }) async => OwlSonic2Json.progressResult(
    await _client.putJson(
      '/v1/me/progress',
      body: {
        'ref': switch (ref) {
          TrackItemRef(:final trackId) => {'kind': 'track', 'id': trackId},
          ExternalLibraryRef(:final externalItemId) => {
            'kind': 'external',
            'id': externalItemId,
          },
        },
        'position_ms': positionMs,
        'duration_ms': ?durationMs,
        'client_updated_at': clientUpdatedAt.toUtc().toIso8601String(),
      },
    ),
  );

  Future<List<ProgressEntry>> progress({
    DateTime? updatedAfter,
    int limit = 100,
  }) async => OwlSonic2Json.progressList(
    await _client.getJson(
      '/v1/me/progress',
      query: {
        'updated_after': updatedAfter?.toUtc().toIso8601String(),
        'limit': limit,
      },
    ),
  );

  // ── Home and Wave ─────────────────────────────────────────────────────

  @override
  Future<HomeFeed> home({String? region}) async => OwlSonic2Json.home(
    await _client.getJson('/v1/home', query: {'region': region}),
  );

  @override
  Future<SectionPage> homeSection(
    String sectionId, {
    int limit = 20,
    String? cursor,
    String? region,
  }) async => OwlSonic2Json.sectionPage(
    await _client.getJson(
      '/v1/home/sections/${_seg(sectionId)}',
      query: {'limit': limit, 'cursor': cursor, 'region': region},
    ),
  );

  /// "Save" for a Home / Wave `shared_asset` item: the server derives the
  /// provider identity and display fields from verified links and trusted
  /// catalog data. No body, no provider hint, no audio. Idempotent (201 new,
  /// 200 already saved); 404 `SHARED_ASSET_NOT_FOUND` means the asset is not
  /// (or no longer) saveable, which says nothing about whether it plays.
  Future<ExternalItem> saveSharedAsset(String assetId) async =>
      OwlSonic2Json.externalItem(
        await _client.postJson(
          '/v1/library/shared-assets/${_seg(assetId)}/save',
        ),
      );

  Future<WavePage> waveCandidates({
    int limit = 50,
    String? cursor,
    Set<String>? kinds,
    String? seedAssetId,
  }) async => OwlSonic2Json.wavePage(
    await _client.getJson(
      '/v1/wave/candidates',
      query: {
        'limit': limit,
        'cursor': cursor,
        'kinds': kinds == null ? null : (kinds.toList()..sort()).join(','),
        'seed_asset_id': seedAssetId,
      },
    ),
  );

  Future<WaveFeedbackResult> putWaveFeedback(
    String assetId,
    WaveFeedbackSignal signal,
  ) async => OwlSonic2Json.waveFeedback(
    await _client.putJson(
      '/v1/wave/feedback',
      body: {'asset_id': assetId, 'signal': signal.wire},
    ),
  );

  Future<void> deleteWaveFeedback(String assetId) =>
      _client.send('DELETE', '/v1/wave/feedback/${_seg(assetId)}');
}
