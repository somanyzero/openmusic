import 'package:equatable/equatable.dart';

// Models of the OwlSonic 2.0 backend contract pinned in
// docs/contract/openapi.2.0.json (sha256 8d53911b...). Field names follow the
// schemas; nothing here is invented.

class ServerLimits extends Equatable {
  const ServerLimits({
    required this.maxUploadBytes,
    required this.maxDurationSeconds,
    required this.acceptedContainers,
    required this.streamUrlTtlSeconds,
  });

  final int maxUploadBytes;
  final int maxDurationSeconds;
  final List<String> acceptedContainers;
  final int streamUrlTtlSeconds;

  @override
  List<Object?> get props => [
    maxUploadBytes,
    maxDurationSeconds,
    acceptedContainers,
    streamUrlTtlSeconds,
  ];
}

/// `GET /v1/capabilities`. [ServerCapabilities.off] stands for a `404`: every
/// 2.0 feature is off on that server.
class ServerCapabilities extends Equatable {
  const ServerCapabilities({
    required this.sharedPlayback,
    required this.sharedIngestion,
    required this.unifiedLibrary,
    required this.home,
    required this.waveCandidates,
    required this.syncCapabilities,
    required this.limits,
    required this.consentVersionRequired,
    required this.serverTime,
    this.sharingAutoPublish = false,
  });

  const ServerCapabilities.off()
    : sharedPlayback = false,
      sharedIngestion = false,
      unifiedLibrary = false,
      home = false,
      waveCandidates = false,
      syncCapabilities = const {},
      limits = null,
      consentVersionRequired = null,
      serverTime = null,
      sharingAutoPublish = false;

  final bool sharedPlayback;
  final bool sharedIngestion;
  final bool unifiedLibrary;
  final bool home;
  final bool waveCandidates;
  final Set<String> syncCapabilities;
  final ServerLimits? limits;
  final int? consentVersionRequired;
  final DateTime? serverTime;
  final bool sharingAutoPublish;

  bool get anyEnabled =>
      sharedPlayback ||
      sharedIngestion ||
      unifiedLibrary ||
      home ||
      waveCandidates;

  @override
  List<Object?> get props => [
    sharedPlayback,
    sharedIngestion,
    unifiedLibrary,
    home,
    waveCandidates,
    syncCapabilities,
    limits,
    consentVersionRequired,
    serverTime,
    sharingAutoPublish,
  ];
}

// ── Playback ────────────────────────────────────────────────────────────

class StreamInfo extends Equatable {
  const StreamInfo({
    required this.url,
    required this.expiresAt,
    required this.expiresIn,
    required this.mimeType,
    required this.contentLength,
    required this.durationMs,
    required this.format,
  });

  /// A bearer URL: held in memory, never logged or persisted.
  final Uri url;
  final DateTime expiresAt;
  final int expiresIn;
  final String mimeType;
  final int contentLength;
  final int durationMs;
  final String format;

  @override
  List<Object?> get props => [
    url,
    expiresAt,
    expiresIn,
    mimeType,
    contentLength,
    durationMs,
    format,
  ];

  @override
  String toString() => 'StreamInfo(<url>, $mimeType, $contentLength bytes)';
}

sealed class ResolveResult extends Equatable {
  const ResolveResult();
}

final class ResolveAvailable extends ResolveResult {
  const ResolveAvailable(this.assetId, this.stream);
  final String assetId;
  final StreamInfo stream;
  @override
  List<Object?> get props => [assetId, stream];
}

enum NotFoundReason { noAsset, formatUnsupported, unknown }

final class ResolveNotFound extends ResolveResult {
  const ResolveNotFound(this.reason);
  final NotFoundReason reason;
  @override
  List<Object?> get props => [reason];
}

final class ResolveTemporarilyUnavailable extends ResolveResult {
  const ResolveTemporarilyUnavailable(this.retryAfterSeconds);
  final int? retryAfterSeconds;
  @override
  List<Object?> get props => [retryAfterSeconds];
}

class AvailabilityEntry extends Equatable {
  const AvailabilityEntry({
    required this.provider,
    required this.providerTrackId,
    required this.available,
  });
  final String provider;
  final String providerTrackId;
  final bool available;
  @override
  List<Object?> get props => [provider, providerTrackId, available];
}

enum PlaybackReportReason { wrongAudio, playbackFailed, corrupt, other }

// ── Sharing ─────────────────────────────────────────────────────────────

class SharingState extends Equatable {
  const SharingState({
    required this.contributeSharedAudio,
    required this.acceptedConsentVersion,
    required this.currentConsentVersion,
    required this.reconsentRequired,
  });
  final bool contributeSharedAudio;
  final int? acceptedConsentVersion;
  final int currentConsentVersion;
  final bool reconsentRequired;

  @override
  List<Object?> get props => [
    contributeSharedAudio,
    acceptedConsentVersion,
    currentConsentVersion,
    reconsentRequired,
  ];
}

// ── Ingestion ───────────────────────────────────────────────────────────

enum IngestionServerState {
  created,
  uploading,
  uploaded,
  processing,
  processed,
  finalized,
  rejected,
  expired,
  cancelled,
  unknown;

  bool get isTerminal => switch (this) {
    finalized || rejected || expired || cancelled => true,
    _ => false,
  };
}

class IngestionClaim extends Equatable {
  const IngestionClaim({
    required this.provider,
    required this.providerTrackId,
    this.catalogTrackId,
  });
  final String provider;
  final String providerTrackId;
  final String? catalogTrackId;
  @override
  List<Object?> get props => [provider, providerTrackId, catalogTrackId];
}

/// Whether a contribution is published to other accounts. Independent of the
/// upload lifecycle ([IngestionServerState]): a `finalized` upload is only
/// `awaitingVerification` until the operator verifies it.
enum PublicationStatus {
  notSubmitted,
  awaitingVerification,
  verifiedSharedReady,
  temporarilyUnavailable,
  rejected,
  revoked,

  /// A value this client does not know yet: shown as "not published".
  unknown;

  static PublicationStatus parse(Object? wire) => switch (wire) {
    null => notSubmitted,
    'not_submitted' => notSubmitted,
    'awaiting_verification' => awaitingVerification,
    'verified_shared_ready' => verifiedSharedReady,
    'temporarily_unavailable' => temporarilyUnavailable,
    'rejected' => rejected,
    'revoked' => revoked,
    _ => unknown,
  };
}

class IngestionView extends Equatable {
  const IngestionView({
    required this.id,
    required this.state,
    required this.sourceSha256,
    required this.sizeBytes,
    required this.claim,
    required this.createdAt,
    required this.updatedAt,
    required this.expiresAt,
    this.assetId,
    this.rejectCode,
    this.retryAfterSeconds,
    this.publicationStatus = PublicationStatus.notSubmitted,
  });
  final String id;
  final IngestionServerState state;
  final PublicationStatus publicationStatus;
  final String sourceSha256;
  final int sizeBytes;
  final IngestionClaim claim;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime expiresAt;
  final String? assetId;
  final String? rejectCode;
  final int? retryAfterSeconds;

  @override
  List<Object?> get props => [
    id,
    state,
    sourceSha256,
    sizeBytes,
    claim,
    createdAt,
    updatedAt,
    expiresAt,
    assetId,
    rejectCode,
    retryAfterSeconds,
    publicationStatus,
  ];
}

class IngestionPage extends Equatable {
  const IngestionPage(this.items, this.nextCursor);
  final List<IngestionView> items;
  final String? nextCursor;
  @override
  List<Object?> get props => [items, nextCursor];
}

// ── Unified library ─────────────────────────────────────────────────────

class ExternalItem extends Equatable {
  const ExternalItem({
    required this.id,
    required this.provider,
    required this.providerTrackId,
    required this.title,
    required this.artistName,
    required this.albumTitle,
    required this.durationMs,
    required this.artworkUrl,
    required this.favorite,
    required this.addedAt,
    required this.updatedAt,
  });
  final String id;
  final String provider;
  final String providerTrackId;
  final String title;
  final String? artistName;
  final String? albumTitle;
  final int? durationMs;
  final String? artworkUrl;
  final bool favorite;
  final DateTime addedAt;
  final DateTime updatedAt;

  @override
  List<Object?> get props => [
    id,
    provider,
    providerTrackId,
    title,
    artistName,
    albumTitle,
    durationMs,
    artworkUrl,
    favorite,
    addedAt,
    updatedAt,
  ];
}

class ExternalPage extends Equatable {
  const ExternalPage(this.items, this.nextCursor);
  final List<ExternalItem> items;
  final String? nextCursor;
  @override
  List<Object?> get props => [items, nextCursor];
}

/// `ItemRef` of playlists and history: a Track or an external item.
sealed class ItemRef extends Equatable {
  const ItemRef();
}

final class TrackItemRef extends ItemRef {
  const TrackItemRef(this.trackId);
  final String trackId;
  @override
  List<Object?> get props => [trackId];
}

final class ExternalLibraryRef extends ItemRef {
  const ExternalLibraryRef(this.externalItemId);
  final String externalItemId;
  @override
  List<Object?> get props => [externalItemId];
}

class PlaylistRefEntry extends Equatable {
  const PlaylistRefEntry({
    required this.id,
    required this.position,
    required this.ref,
    required this.title,
    required this.artistName,
    required this.albumTitle,
    required this.available,
  });
  final String id;
  final int position;
  final ItemRef ref;
  final String title;
  final String? artistName;
  final String? albumTitle;
  final bool available;
  @override
  List<Object?> get props => [
    id,
    position,
    ref,
    title,
    artistName,
    albumTitle,
    available,
  ];
}

class PlaylistRefs extends Equatable {
  const PlaylistRefs(this.playlistId, this.items);
  final String playlistId;
  final List<PlaylistRefEntry> items;
  @override
  List<Object?> get props => [playlistId, items];
}

class ExternalPlayEvent extends Equatable {
  const ExternalPlayEvent({
    required this.id,
    required this.externalItemId,
    required this.playedAt,
    required this.listenedMs,
  });
  final String id;
  final String externalItemId;
  final DateTime playedAt;
  final int listenedMs;
  @override
  List<Object?> get props => [id, externalItemId, playedAt, listenedMs];
}

class ExternalPlayEventsResult extends Equatable {
  const ExternalPlayEventsResult(this.accepted, this.duplicates);
  final int accepted;
  final int duplicates;
  @override
  List<Object?> get props => [accepted, duplicates];
}

class ProgressEntry extends Equatable {
  const ProgressEntry({
    required this.ref,
    required this.positionMs,
    required this.durationMs,
    required this.clientUpdatedAt,
    required this.updatedAt,
  });
  final ItemRef ref;
  final int positionMs;
  final int? durationMs;
  final DateTime clientUpdatedAt;
  final DateTime updatedAt;
  @override
  List<Object?> get props => [
    ref,
    positionMs,
    durationMs,
    clientUpdatedAt,
    updatedAt,
  ];
}

class ProgressResult extends Equatable {
  const ProgressResult(this.applied, this.progress);
  final bool applied;
  final ProgressEntry progress;
  @override
  List<Object?> get props => [applied, progress];
}

// ── Home and Wave ───────────────────────────────────────────────────────

enum HomeSectionId {
  continueListening,
  recentLibrary,
  sharedNew,
  recommended,
  popular,
  youtubeTop,
  spotifyTop,
  soundcloudTop,
  unknown,
}

enum HomeSectionStatus { ok, empty, degraded }

enum HomeAvailability { cloudMember, sharedReady, unknown }

enum HomeRefKind { track, external, sharedAsset, chartEntry }

enum ChartFreshness { fresh, stale, none }

class ChartItemInfo extends Equatable {
  const ChartItemInfo({
    required this.rank,
    required this.provider,
    required this.providerTrackId,
  });
  final int rank;
  final String provider;
  final String providerTrackId;
  @override
  List<Object?> get props => [rank, provider, providerTrackId];
}

class ChartSectionInfo extends Equatable {
  const ChartSectionInfo({
    required this.provider,
    required this.chartKind,
    required this.region,
    required this.freshness,
    required this.providerStatus,
    this.observedAt,
    this.refreshedAt,
    this.dataSource,
    this.rankingBasis,
  });
  final String provider;
  final String chartKind;
  final String region;
  final DateTime? observedAt;
  final DateTime? refreshedAt;
  final String? dataSource;
  final String? rankingBasis;
  final ChartFreshness freshness;
  final String providerStatus;
  @override
  List<Object?> get props => [
    provider,
    chartKind,
    region,
    observedAt,
    refreshedAt,
    dataSource,
    rankingBasis,
    freshness,
    providerStatus,
  ];
}

class HomeItem extends Equatable {
  const HomeItem({
    required this.kind,
    required this.id,
    required this.title,
    required this.artists,
    required this.durationMs,
    required this.hasArtwork,
    required this.availability,
    this.reason,
    this.providerHint,
    this.chart,
  });
  final HomeRefKind kind;
  final String id;
  final String title;
  final List<String> artists;
  final int? durationMs;
  final bool hasArtwork;
  final HomeAvailability availability;
  final String? reason;
  final ({String provider, String providerTrackId})? providerHint;
  final ChartItemInfo? chart;
  @override
  List<Object?> get props => [
    kind,
    id,
    title,
    artists,
    durationMs,
    hasArtwork,
    availability,
    reason,
    providerHint,
    chart,
  ];
}

class HomeSection extends Equatable {
  const HomeSection({
    required this.id,
    required this.status,
    required this.items,
    required this.nextCursor,
    this.chart,
  });
  final HomeSectionId id;
  final HomeSectionStatus status;
  final List<HomeItem> items;
  final String? nextCursor;
  final ChartSectionInfo? chart;
  @override
  List<Object?> get props => [id, status, items, nextCursor, chart];
}

class WaveModes extends Equatable {
  const WaveModes({
    required this.myLibrary,
    required this.balanced,
    required this.discover,
  });
  final bool myLibrary;
  final bool balanced;
  final bool discover;
  @override
  List<Object?> get props => [myLibrary, balanced, discover];
}

class HomeFeed extends Equatable {
  const HomeFeed(this.generatedAt, this.sections, this.waveModes);
  final DateTime generatedAt;
  final List<HomeSection> sections;
  final WaveModes waveModes;
  @override
  List<Object?> get props => [generatedAt, sections, waveModes];
}

class SectionPage extends Equatable {
  const SectionPage(this.id, this.items, this.nextCursor, {this.chart});
  final HomeSectionId id;
  final List<HomeItem> items;
  final String? nextCursor;
  final ChartSectionInfo? chart;
  @override
  List<Object?> get props => [id, items, nextCursor, chart];
}

class ServerCandidateAnalysis extends Equatable {
  const ServerCandidateAnalysis({
    required this.embedding,
    required this.embeddingDimension,
    required this.analysisVersion,
    required this.embeddingModel,
    required this.embeddingVersion,
    required this.valence,
    required this.arousal,
    required this.emotionVersion,
  });
  final List<double> embedding;
  final int embeddingDimension;
  final int analysisVersion;
  final String embeddingModel;
  final String embeddingVersion;
  final double valence;
  final double arousal;
  final String emotionVersion;
  @override
  List<Object?> get props => [
    embedding,
    embeddingDimension,
    analysisVersion,
    embeddingModel,
    embeddingVersion,
    valence,
    arousal,
    emotionVersion,
  ];
}

enum WaveRefKind { sharedAsset, track }

enum WaveAvailability { sharedReady, cloudMemberAddable }

class ServerWaveCandidate extends Equatable {
  const ServerWaveCandidate({
    required this.kind,
    required this.id,
    required this.title,
    required this.artists,
    required this.durationMs,
    required this.hasArtwork,
    required this.availability,
    required this.analysis,
    this.catalogTrackId,
    this.providerHint,
    this.similarity,
  });
  final WaveRefKind kind;
  final String id;
  final String title;
  final List<String> artists;
  final int? durationMs;
  final bool hasArtwork;
  final WaveAvailability availability;
  final ServerCandidateAnalysis analysis;
  final String? catalogTrackId;
  final ({String provider, String providerTrackId})? providerHint;

  /// Cosine similarity to the seed on a seeded page, else null.
  final double? similarity;
  @override
  List<Object?> get props => [
    similarity,
    kind,
    id,
    title,
    artists,
    durationMs,
    hasArtwork,
    availability,
    analysis,
    catalogTrackId,
    providerHint,
  ];
}

enum WaveSeedStatus { ok, seedNotAnalyzed }

/// Echo of `seed_asset_id` on a "More like this" page.
class WaveSeed extends Equatable {
  const WaveSeed(this.assetId, this.status);
  final String assetId;
  final WaveSeedStatus status;
  @override
  List<Object?> get props => [assetId, status];
}

class WavePage extends Equatable {
  const WavePage(this.items, this.nextCursor, this.hasMore, {this.seed});
  final List<ServerWaveCandidate> items;
  final String? nextCursor;
  final bool hasMore;

  /// Present only on a seeded page.
  final WaveSeed? seed;
  @override
  List<Object?> get props => [items, nextCursor, hasMore, seed];
}

enum WaveFeedbackSignal {
  dontRecommend('dont_recommend'),
  moreLikeThis('more_like_this');

  const WaveFeedbackSignal(this.wire);
  final String wire;
}

class WaveFeedbackResult extends Equatable {
  const WaveFeedbackResult({
    required this.assetId,
    required this.signal,
    required this.updatedAt,
  });
  final String assetId;
  final WaveFeedbackSignal signal;
  final DateTime updatedAt;
  @override
  List<Object?> get props => [assetId, signal, updatedAt];
}
