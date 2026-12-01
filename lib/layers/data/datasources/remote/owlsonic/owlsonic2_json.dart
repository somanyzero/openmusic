import 'package:owlsonic/core/network/owlsonic/owlsonic_api_client.dart';
import 'package:owlsonic/layers/data/datasources/remote/owlsonic/owlsonic_json.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';

/// Strict decoders for the 2.0 schemas of docs/contract/openapi.2.0.json. A
/// shape mismatch becomes an `invalid_response` exception. Unknown extra
/// fields are ignored; unknown enum values never crash a decoder where the
/// schema allows the server to grow (ingestion state, not-found reason).
class OwlSonic2Json {
  const OwlSonic2Json._();

  static T _g<T>(String schema, T Function() decode) =>
      OwlSonicJson.guard(schema, decode);

  static Map<String, dynamic> _map(Object? v) =>
      Map<String, dynamic>.from(v as Map);
  static List<Map<String, dynamic>> _maps(Object? v) =>
      (v as List).map(_map).toList(growable: false);
  static List<String> _strings(Object? v) =>
      (v as List).map((e) => e as String).toList(growable: false);
  static DateTime _date(Object? v) => DateTime.parse(v as String);
  static int? _intOrNull(Object? v) => v == null ? null : v as int;
  static String? _strOrNull(Object? v) => v == null ? null : v as String;

  static ServerCapabilities capabilities(JsonMap j) =>
      _g('CapabilitiesResponse', () {
        final f = _map(j['api_features']);
        final l = _map(j['limits']);
        final sharing = _map(j['sharing']);
        return ServerCapabilities(
          sharedPlayback: f['shared_playback'] as bool,
          sharedIngestion: f['shared_ingestion'] as bool,
          unifiedLibrary: f['unified_library'] as bool,
          home: f['home'] as bool,
          waveCandidates: f['wave_candidates'] as bool,
          syncCapabilities: _strings(j['sync_capabilities']).toSet(),
          limits: ServerLimits(
            maxUploadBytes: l['max_upload_bytes'] as int,
            maxDurationSeconds: l['max_duration_seconds'] as int,
            acceptedContainers: _strings(l['accepted_containers']),
            streamUrlTtlSeconds: l['stream_url_ttl_seconds'] as int,
          ),
          consentVersionRequired: sharing['consent_version_required'] as int,
          sharingAutoPublish: sharing['auto_publish'] == true,
          serverTime: _date(j['server_time']),
        );
      });

  static StreamInfo _stream(Object? v) {
    final s = _map(v);
    final url = Uri.parse(s['url'] as String);
    if (!url.hasScheme || url.host.isEmpty) {
      throw const FormatException('stream url');
    }
    return StreamInfo(
      url: url,
      expiresAt: _date(s['expires_at']),
      expiresIn: s['expires_in'] as int,
      mimeType: s['mime_type'] as String,
      contentLength: s['content_length'] as int,
      durationMs: s['duration_ms'] as int,
      format: s['format'] as String,
    );
  }

  static ResolveResult resolve(JsonMap j) => _g('ResolveResponse', () {
    switch (j['status']) {
      case 'AVAILABLE':
        final id = j['asset_id'];
        if (id is! String || j['stream'] == null) {
          throw const FormatException('AVAILABLE without asset or stream');
        }
        return ResolveAvailable(id, _stream(j['stream']));
      case 'NOT_FOUND':
        return ResolveNotFound(switch (j['reason']) {
          'NO_ASSET' => NotFoundReason.noAsset,
          'FORMAT_UNSUPPORTED' => NotFoundReason.formatUnsupported,
          _ => NotFoundReason.unknown,
        });
      case 'TEMPORARILY_UNAVAILABLE':
        return ResolveTemporarilyUnavailable(
          _intOrNull(j['retry_after_seconds']),
        );
      default:
        throw const FormatException('resolve status');
    }
  });

  static List<AvailabilityEntry> availability(JsonMap j) => _g(
    'AvailabilityResponse',
    () => [
      for (final i in _maps(j['items']))
        AvailabilityEntry(
          provider: i['provider'] as String,
          providerTrackId: i['provider_track_id'] as String,
          available: i['available'] as bool,
        ),
    ],
  );

  static SharingState sharing(JsonMap j) => _g(
    'SharingState',
    () => SharingState(
      contributeSharedAudio: j['contribute_shared_audio'] as bool,
      acceptedConsentVersion: _intOrNull(j['accepted_consent_version']),
      currentConsentVersion: j['current_consent_version'] as int,
      reconsentRequired: j['reconsent_required'] as bool,
    ),
  );

  static IngestionServerState _ingestionState(Object? v) =>
      IngestionServerState.values.firstWhere(
        (s) => s.name == v,
        orElse: () => IngestionServerState.unknown,
      );

  static IngestionView ingestion(JsonMap j) => _g('IngestionView', () {
    final c = _map(j['claim']);
    return IngestionView(
      id: j['id'] as String,
      state: _ingestionState(j['state']),
      sourceSha256: j['source_sha256'] as String,
      sizeBytes: j['size_bytes'] as int,
      claim: IngestionClaim(
        provider: c['provider'] as String,
        providerTrackId: c['provider_track_id'] as String,
        catalogTrackId: _strOrNull(c['catalog_track_id']),
      ),
      createdAt: _date(j['created_at']),
      updatedAt: _date(j['updated_at']),
      expiresAt: _date(j['expires_at']),
      assetId: _strOrNull(j['asset_id']),
      rejectCode: _strOrNull(j['reject_code']),
      retryAfterSeconds: _intOrNull(j['retry_after_seconds']),
      publicationStatus: PublicationStatus.parse(j['publication_status']),
    );
  });

  static IngestionPage ingestionPage(JsonMap j) => _g(
    'IngestionPage',
    () => IngestionPage([
      for (final i in _maps(j['items'])) ingestion(i),
    ], _strOrNull(j['next_cursor'])),
  );

  static ExternalItem externalItem(JsonMap j) => _g(
    'ExternalItem',
    () => ExternalItem(
      id: j['id'] as String,
      provider: j['provider'] as String,
      providerTrackId: j['provider_track_id'] as String,
      title: j['title'] as String,
      artistName: _strOrNull(j['artist_name']),
      albumTitle: _strOrNull(j['album_title']),
      durationMs: _intOrNull(j['duration_ms']),
      artworkUrl: _strOrNull(j['artwork_url']),
      favorite: j['favorite'] as bool,
      addedAt: _date(j['added_at']),
      updatedAt: _date(j['updated_at']),
    ),
  );

  static ExternalPage externalPage(JsonMap j) => _g(
    'ExternalPage',
    () => ExternalPage([
      for (final i in _maps(j['items'])) externalItem(i),
    ], _strOrNull(j['next_cursor'])),
  );

  /// `ItemRefOut` (playlist refs) and `ItemRef` (sync): exactly the id that
  /// belongs to the kind must be present.
  static ItemRef itemRef(Object? v) {
    final r = _map(v);
    switch (r['kind']) {
      case 'track':
        return TrackItemRef(r['track_id'] as String);
      case 'external':
        return ExternalLibraryRef(r['external_item_id'] as String);
      default:
        throw const FormatException('item ref kind');
    }
  }

  static PlaylistRefs playlistRefs(JsonMap j) => _g(
    'PlaylistRefs',
    () => PlaylistRefs(j['playlist_id'] as String, [
      for (final i in _maps(j['items'])) playlistRefEntry(i),
    ]),
  );

  static PlaylistRefEntry playlistRefEntry(JsonMap i) => _g(
    'PlaylistRefOut',
    () => PlaylistRefEntry(
      id: i['id'] as String,
      position: i['position'] as int,
      ref: itemRef(i['ref']),
      title: i['title'] as String,
      artistName: _strOrNull(i['artist_name']),
      albumTitle: _strOrNull(i['album_title']),
      available: i['available'] as bool,
    ),
  );

  static ExternalPlayEventsResult playEvents(JsonMap j) => _g(
    'PlayEventsResult',
    () =>
        ExternalPlayEventsResult(j['accepted'] as int, j['duplicates'] as int),
  );

  static ProgressEntry progressEntry(Object? v) => _g('ProgressItem', () {
    final p = _map(v);
    final r = _map(p['ref']);
    final id = r['id'] as String;
    return ProgressEntry(
      ref: switch (r['kind']) {
        'track' => TrackItemRef(id),
        'external' => ExternalLibraryRef(id),
        _ => throw const FormatException('progress ref'),
      },
      positionMs: p['position_ms'] as int,
      durationMs: _intOrNull(p['duration_ms']),
      clientUpdatedAt: _date(p['client_updated_at']),
      updatedAt: _date(p['updated_at']),
    );
  });

  static ProgressResult progressResult(JsonMap j) => _g(
    'ProgressResult',
    () => ProgressResult(j['applied'] as bool, progressEntry(j['progress'])),
  );

  static List<ProgressEntry> progressList(JsonMap j) => _g(
    'ProgressList',
    () => [for (final i in _maps(j['items'])) progressEntry(i)],
  );

  static HomeSectionId _sectionId(Object? v) => switch (v) {
    'continue_listening' => HomeSectionId.continueListening,
    'recent_library' => HomeSectionId.recentLibrary,
    'shared_new' => HomeSectionId.sharedNew,
    'recommended' => HomeSectionId.recommended,
    'popular' => HomeSectionId.popular,
    'youtube_top' => HomeSectionId.youtubeTop,
    'spotify_top' => HomeSectionId.spotifyTop,
    'soundcloud_top' => HomeSectionId.soundcloudTop,
    String() => HomeSectionId.unknown,
    _ => throw const FormatException('section id'),
  };

  static ChartSectionInfo? _chartSection(Object? v) {
    if (v == null) return null;
    final c = _map(v);
    return ChartSectionInfo(
      provider: c['provider'] as String,
      chartKind: c['chart_kind'] as String,
      region: c['region'] as String,
      freshness: switch (c['freshness']) {
        'fresh' => ChartFreshness.fresh,
        'stale' => ChartFreshness.stale,
        'none' => ChartFreshness.none,
        _ => throw const FormatException('chart freshness'),
      },
      providerStatus: c['provider_status'] as String,
      observedAt: c['observed_at'] == null ? null : _date(c['observed_at']),
      refreshedAt: c['refreshed_at'] == null ? null : _date(c['refreshed_at']),
      dataSource: _strOrNull(c['data_source']),
      rankingBasis: _strOrNull(c['ranking_basis']),
    );
  }

  static HomeItem _homeItem(Map<String, dynamic> i) {
    final r = _map(i['item_ref']);
    final hint = i['provider_hint'] == null ? null : _map(i['provider_hint']);
    final chart = i['chart'] == null ? null : _map(i['chart']);
    return HomeItem(
      kind: switch (r['kind']) {
        'track' => HomeRefKind.track,
        'external' => HomeRefKind.external,
        'shared_asset' => HomeRefKind.sharedAsset,
        'chart_entry' => HomeRefKind.chartEntry,
        _ => throw const FormatException('home ref kind'),
      },
      id: r['id'] as String,
      title: i['title'] as String,
      artists: _strings(i['artists']),
      durationMs: _intOrNull(i['duration_ms']),
      hasArtwork: i['has_artwork'] as bool,
      availability: switch (i['availability']) {
        'cloud_member' => HomeAvailability.cloudMember,
        'shared_ready' => HomeAvailability.sharedReady,
        'unknown' => HomeAvailability.unknown,
        _ => throw const FormatException('home availability'),
      },
      reason: _strOrNull(i['reason']),
      providerHint: hint == null
          ? null
          : (
              provider: hint['provider'] as String,
              providerTrackId: hint['provider_track_id'] as String,
            ),
      chart: chart == null
          ? null
          : ChartItemInfo(
              rank: chart['rank'] as int,
              provider: chart['provider'] as String,
              providerTrackId: chart['provider_track_id'] as String,
            ),
    );
  }

  static HomeFeed home(JsonMap j) => _g('HomeResponse', () {
    final modes = _map(_map(j['wave'])['modes']);
    return HomeFeed(
      _date(j['generated_at']),
      [
        for (final s in _maps(j['sections']))
          HomeSection(
            id: _sectionId(s['id']),
            status: switch (s['status']) {
              'ok' => HomeSectionStatus.ok,
              'empty' => HomeSectionStatus.empty,
              'degraded' => HomeSectionStatus.degraded,
              _ => throw const FormatException('section status'),
            },
            items: [for (final i in _maps(s['items'])) _homeItem(i)],
            nextCursor: _strOrNull(s['next_cursor']),
            chart: _chartSection(s['chart']),
          ),
      ],
      WaveModes(
        myLibrary: modes['my_library'] as bool,
        balanced: modes['balanced'] as bool,
        discover: modes['discover'] as bool,
      ),
    );
  });

  static SectionPage sectionPage(JsonMap j) => _g(
    'SectionPage',
    () => SectionPage(
      _sectionId(j['id']),
      [for (final i in _maps(j['items'])) _homeItem(i)],
      _strOrNull(j['next_cursor']),
      chart: _chartSection(j['chart']),
    ),
  );

  static ServerCandidateAnalysis _analysis(Object? v) {
    final a = _map(v);
    final embedding = (a['embedding'] as List)
        .map((e) => (e as num).toDouble())
        .toList(growable: false);
    final dimension = a['embedding_dimension'] as int;
    if (dimension <= 0 || embedding.length != dimension) {
      throw const FormatException('embedding length');
    }
    if (embedding.any((e) => !e.isFinite)) {
      throw const FormatException('embedding value');
    }
    final valence = (a['valence'] as num).toDouble();
    final arousal = (a['arousal'] as num).toDouble();
    if (!valence.isFinite || !arousal.isFinite) {
      throw const FormatException('emotion value');
    }
    return ServerCandidateAnalysis(
      embedding: embedding,
      embeddingDimension: dimension,
      analysisVersion: a['analysis_version'] as int,
      embeddingModel: a['embedding_model'] as String,
      embeddingVersion: a['embedding_version'] as String,
      valence: valence,
      arousal: arousal,
      emotionVersion: a['emotion_version'] as String,
    );
  }

  static WavePage wavePage(JsonMap j) => _g('WavePage', () {
    return WavePage(
      [
        for (final i in _maps(j['items']))
          () {
            final r = _map(i['item_ref']);
            final hint = i['provider_hint'] == null
                ? null
                : _map(i['provider_hint']);
            return ServerWaveCandidate(
              kind: switch (r['kind']) {
                'shared_asset' => WaveRefKind.sharedAsset,
                'track' => WaveRefKind.track,
                _ => throw const FormatException('wave ref kind'),
              },
              id: r['id'] as String,
              title: i['title'] as String,
              artists: _strings(i['artists']),
              durationMs: _intOrNull(i['duration_ms']),
              hasArtwork: i['has_artwork'] as bool,
              availability: switch (i['availability']) {
                'shared_ready' => WaveAvailability.sharedReady,
                'cloud_member_addable' => WaveAvailability.cloudMemberAddable,
                _ => throw const FormatException('wave availability'),
              },
              analysis: _analysis(i['analysis']),
              similarity: (i['similarity'] as num?)?.toDouble(),
              catalogTrackId: _strOrNull(i['catalog_track_id']),
              providerHint: hint == null
                  ? null
                  : (
                      provider: hint['provider'] as String,
                      providerTrackId: hint['provider_track_id'] as String,
                    ),
            );
          }(),
      ],
      _strOrNull(j['next_cursor']),
      j['has_more'] as bool,
      seed: j['seed'] == null
          ? null
          : WaveSeed(
              _map(j['seed'])['asset_id'] as String,
              _map(j['seed'])['status'] == 'seed_not_analyzed'
                  ? WaveSeedStatus.seedNotAnalyzed
                  : WaveSeedStatus.ok,
            ),
    );
  });

  static WaveFeedbackResult waveFeedback(JsonMap j) =>
      _g('WaveFeedbackOut', () {
        return WaveFeedbackResult(
          assetId: j['asset_id'] as String,
          signal: switch (j['signal']) {
            'dont_recommend' => WaveFeedbackSignal.dontRecommend,
            'more_like_this' => WaveFeedbackSignal.moreLikeThis,
            _ => throw const FormatException('wave feedback signal'),
          },
          updatedAt: _date(j['updated_at']),
        );
      });
}
