import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:owlsonic/core/network/owlsonic/auth_session.dart';
import 'package:owlsonic/core/services/cloud/cloud_offline_library.dart';
import 'package:owlsonic/core/services/cloud/local_library_migration.dart';
import 'package:owlsonic/core/services/track_source_resolver.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/core/utils/audio_file_name.dart';
import 'package:owlsonic/layers/data/repositories/cloud_local_store.dart';
import 'package:owlsonic/layers/domain/entities/artist.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_upload.dart';
import 'package:owlsonic/layers/domain/entities/resolved_track_input.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/repositories/cloud_repositories.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_source.dart';
import 'package:owlsonic/layers/domain/usecases/add_track_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/queue_lyrics_resolution_use_case.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

enum AccountTrackOp { addingToAccount, downloadingOffline }

enum AccountAddOutcome {
  claimedZeroUpload,
  uploadedToCloud,
  downloadedLocallyWhileSignedOut,
  alreadyInLibrary,
}

enum AccountDownloadOutcome {
  queuedDeviceDownload,
  downloadedFromCloud,
  alreadyOnDevice,
}

/// Unified coordinator for the two user-facing library actions:
/// - `+` ([addToAccount]): puts the track into the user's OwlSonic cloud
///   library (`0 MB` kept on local disk; instant zero-upload claim when the
///   server already holds verified audio, otherwise temp-staged upload + cleanup).
/// - `⬇` ([downloadToDevice]): keeps an offline `.m4a` copy on this device AND
///   ensures the track is in the user's cloud library when signed in.
class AccountTrackService {
  AccountTrackService({
    required AuthSession session,
    required bool configured,
    required TrackRepository tracks,
    required TrackSourceResolver trackResolver,
    required AddTrackUseCase addTrackUseCase,
    required CloudTrackUploadRepository uploader,
    required CloudLocalStore localStore,
    required String appDir,
    CloudProviderClaimRepository? claimer,
    CloudOfflineLibrary? offlineLibrary,
    LocalLibraryMigration? migration,
    QueueLyricsResolutionUseCase? queueLyrics,
    void Function()? onLibraryChanged,
    Dio? dio,
    Uuid uuid = const Uuid(),
  }) : _session = session,
       _configured = configured,
       _tracks = tracks,
       _trackResolver = trackResolver,
       _addTrackUseCase = addTrackUseCase,
       _uploader = uploader,
       _local = localStore,
       _appDir = appDir,
       _claimer = claimer,
       _offline = offlineLibrary,
       _migration = migration,
       _queueLyrics = queueLyrics,
       _onLibraryChanged = onLibraryChanged,
       _dio =
           dio ??
           Dio(
             BaseOptions(
               connectTimeout: const Duration(seconds: 10),
               receiveTimeout: const Duration(seconds: 20),
             ),
           ),
       _uuid = uuid;

  final AuthSession _session;
  final bool _configured;
  final TrackRepository _tracks;
  final TrackSourceResolver _trackResolver;
  final AddTrackUseCase _addTrackUseCase;
  final CloudTrackUploadRepository _uploader;
  final CloudLocalStore _local;
  final String _appDir;
  final CloudProviderClaimRepository? _claimer;
  final CloudOfflineLibrary? _offline;
  final LocalLibraryMigration? _migration;
  final QueueLyricsResolutionUseCase? _queueLyrics;
  final void Function()? _onLibraryChanged;
  final Dio _dio;
  final Uuid _uuid;

  static const _artworkExtensions = <String, String>{
    'image/jpeg': 'jpg',
    'image/jpg': 'jpg',
    'image/png': 'png',
    'image/webp': 'webp',
  };
  static const _maxArtworkBytes = 10 * 1024 * 1024;

  final ValueNotifier<Map<String, AccountTrackOp>> _operations = ValueNotifier(
    const {},
  );

  ValueListenable<Map<String, AccountTrackOp>> get operations => _operations;

  bool get isCloudSignedIn => _configured && _session.isSignedIn;

  static String previewKey(TrackPreview preview) =>
      '${preview.source.name}:${preview.id}';

  static String cloudTrackOpKey(String trackId) => 'cloud:$trackId';

  AccountTrackOp? opForPreview(TrackPreview preview) =>
      _operations.value[previewKey(preview)];

  bool isDownloadingCloudTrack(String trackId) =>
      _operations.value[cloudTrackOpKey(trackId)] ==
      AccountTrackOp.downloadingOffline;

  static bool hasLocalFile(Track track) =>
      track.filePath != null && track.filePath!.trim().isNotEmpty;

  static final _bracketNoise = RegExp(
    r'\s*[\(\[]\s*(?:official|audio|video|visualizer|lyrics?|hd|hq|4k|explicit|clean|remaster[^)\]]*)\s*[\)\]]\s*',
    caseSensitive: false,
  );
  static final _nonWord = RegExp(r'[^\p{L}\p{N}\s]+', unicode: true);
  static final _spaces = RegExp(r'\s+');

  static String _norm(String raw) {
    final stripped = raw.replaceAll(_bracketNoise, ' ').toLowerCase();
    return stripped.replaceAll(_nonWord, ' ').replaceAll(_spaces, ' ').trim();
  }

  /// Finds an existing `Library` track matching [preview] by provider identity
  /// first, then by normalized canonical `(title, artist)` + close duration.
  static Track? findLibraryMatch(List<Track> tracks, TrackPreview preview) {
    final identity = '${preview.source.name}:${preview.id}';
    for (final track in tracks) {
      if (track.contentIdentity == identity) return track;
      final media = track.source.media;
      if (media != null &&
          media.type == preview.source &&
          media.id == preview.id) {
        return track;
      }
      if (preview.originalUrl.isNotEmpty &&
          track.source.originalUrl == preview.originalUrl) {
        return track;
      }
    }

    final targetTitle = _norm(preview.title);
    final targetArtist = _norm(preview.artist);
    if (targetTitle.isEmpty) return null;

    for (final track in tracks) {
      final candTitle = _norm(track.title);
      if (candTitle != targetTitle) continue;
      final candArtists = track.artists
          .map((a) => _norm(a.name))
          .where((a) => a.isNotEmpty)
          .toList(growable: false);
      final artistMatches =
          targetArtist.isEmpty ||
          candArtists.any(
            (a) =>
                a == targetArtist ||
                a.contains(targetArtist) ||
                targetArtist.contains(a),
          );
      if (!artistMatches) continue;
      if (preview.duration != null &&
          preview.duration! > Duration.zero &&
          track.duration > Duration.zero) {
        final delta = (track.duration.inSeconds - preview.duration!.inSeconds)
            .abs();
        if (delta > 8) continue;
      }
      return track;
    }
    return null;
  }

  void _setOp(String key, AccountTrackOp? op) {
    final next = Map<String, AccountTrackOp>.of(_operations.value);
    if (op == null) {
      next.remove(key);
    } else {
      next[key] = op;
    }
    _operations.value = Map.unmodifiable(next);
  }

  Future<void> _queueLyricsById(String trackId) async {
    final queue = _queueLyrics;
    if (queue == null) return;
    final track = await _tracks.getTrackById(trackId);
    if (track != null) unawaited(queue.call(track));
  }

  /// `+` action: adds [preview] to the user's cloud account without keeping a
  /// permanent `.m4a` file on this device. Falls back to [downloadToDevice]
  /// when the user is signed out.
  ///
  /// When [pendingTrackId] is provided (for hydrating an already-materialized
  /// connected-service track), the existing local `Track` row is upgraded in
  /// place (or merged into an already-claimed pool `Track`) so playlists and
  /// likes remain intact.
  Future<AccountAddOutcome> addToAccount(
    TrackPreview preview, {
    String? pendingTrackId,
  }) async {
    final key = previewKey(preview);
    if (_operations.value.containsKey(key)) {
      return AccountAddOutcome.alreadyInLibrary;
    }

    final allTracks = await _tracks.getTracks();
    final existing = findLibraryMatch(allTracks, preview);
    if (existing != null && existing.id != pendingTrackId) {
      if (pendingTrackId != null) {
        await _local.mergeTrackIntoWinner(
          duplicateTrackId: pendingTrackId,
          winnerTrackId: existing.id,
        );
        _onLibraryChanged?.call();
      }
      return AccountAddOutcome.alreadyInLibrary;
    }
    if (pendingTrackId != null) {
      final pendingRow = allTracks
          .where((t) => t.id == pendingTrackId)
          .firstOrNull;
      if (pendingRow != null &&
          (pendingRow.isCloudTrack || hasLocalFile(pendingRow))) {
        return AccountAddOutcome.alreadyInLibrary;
      }
    }

    if (!isCloudSignedIn) {
      if (pendingTrackId != null) {
        return AccountAddOutcome.alreadyInLibrary;
      }
      await downloadToDevice(preview);
      return AccountAddOutcome.downloadedLocallyWhileSignedOut;
    }

    final epoch = _session.epoch;
    final providerWire = _claimProviderWire(preview.source);
    _setOp(key, AccountTrackOp.addingToAccount);

    String? downloadedAudioFullPath;
    String? downloadedAudioRelName;
    var audioExistedBefore = false;
    File? tempArtworkFile;

    try {
      // 1. Zero-upload fast path (`~100 ms`, `0` bytes transferred) when the
      //    OwlSonic pool already holds verified audio for `(provider, id)`.
      final claimer = _claimer;
      if (claimer != null && providerWire != null && preview.id.isNotEmpty) {
        final desiredId = pendingTrackId ?? _uuid.v7();
        final claimed = await _session.bind(
          epoch,
          () => claimer.claimProviderTrack(
            trackId: desiredId,
            provider: providerWire,
            providerTrackId: preview.id,
            title: preview.title.trim().isEmpty ? preview.id : preview.title,
            artistName: preview.artist.trim().isEmpty ? null : preview.artist,
            albumTitle: preview.album,
            year: preview.year,
          ),
        );
        if (claimed != null && _session.isCurrent(epoch)) {
          await _local.upsertClaimedProviderItem(
            claimed,
            provider: preview.source.name,
            providerTrackId: preview.id,
            providerUrl: preview.originalUrl.isEmpty
                ? null
                : preview.originalUrl,
            fallbackArtworkUrl: preview.artworkUrl,
          );
          if (pendingTrackId != null && claimed.id != pendingTrackId) {
            await _local.mergeTrackIntoWinner(
              duplicateTrackId: pendingTrackId,
              winnerTrackId: claimed.id,
            );
          }
          await _queueLyricsById(claimed.id);
          _onLibraryChanged?.call();
          return AccountAddOutcome.claimedZeroUpload;
        }
      }

      // 2. Cold path: stage audio via the client's provider source, upload to
      //    OwlSonic R2 (`preflight` + presigned PUT), insert cloud-only track,
      //    and remove staged files in `finally` so `0 MB` stays on local disk.
      final source = _trackResolver.resolveByType(preview.source);
      var activePreview = preview;
      final expectedBase =
          '${audioFileBase(artist: preview.artist, title: preview.title, source: preview.source.name, id: preview.id)}.m4a';
      audioExistedBefore = await File(p.join(_appDir, expectedBase)).exists();

      String downloaded;
      try {
        downloaded = await source.download(activePreview);
      } on Object {
        if (source is TrackAudioFallback) {
          final fallback = await (source as TrackAudioFallback).findFallback(
            _syntheticTrackForFallback(preview),
          );
          if (fallback == null) rethrow;
          activePreview = fallback.copyWith(
            title: preview.title,
            artist: preview.artist,
            album: preview.album ?? fallback.album,
            artworkUrl: preview.artworkUrl ?? fallback.artworkUrl,
          );
          final fallbackSource = _trackResolver.resolveByType(
            activePreview.source,
          );
          final fbExpected =
              '${audioFileBase(artist: activePreview.artist, title: activePreview.title, source: activePreview.source.name, id: activePreview.id)}.m4a';
          audioExistedBefore = await File(p.join(_appDir, fbExpected)).exists();
          downloaded = await fallbackSource.download(activePreview);
        } else {
          rethrow;
        }
      }

      downloadedAudioRelName = downloaded;
      downloadedAudioFullPath = p.isAbsolute(downloaded)
          ? downloaded
          : p.join(_appDir, downloaded);

      tempArtworkFile = await _stageTempArtwork(
        preview.artworkUrl ?? activePreview.artworkUrl,
      );

      if (!_session.isCurrent(epoch)) {
        throw StateError('Session changed during cloud track staging');
      }

      final communityProvider = communityProviderFor(activePreview.source);
      final isDirectCommunity =
          communityProvider == 'youtube' || communityProvider == 'soundcloud';
      final trackId = pendingTrackId ?? _uuid.v7();
      final request = CloudUploadRequest(
        localId: 'stage:$trackId',
        audioPath: downloadedAudioFullPath,
        artworkPath: tempArtworkFile?.path,
        idempotencyKey: 'owlsonic-stage:${_uuid.v4()}',
        manifest: TrackManifest(
          trackId: trackId,
          title: preview.title.trim().isEmpty ? preview.id : preview.title,
          artistName: preview.artist.trim().isEmpty ? null : preview.artist,
          albumTitle: preview.album ?? activePreview.album,
          year: preview.year ?? activePreview.year,
          sourceProvider: communityProvider,
          providerTrackId: isDirectCommunity ? activePreview.id : null,
          providerDurationMs: isDirectCommunity
              ? activePreview.duration?.inMilliseconds
              : null,
        ),
      );

      final uploaded = await _session.bind(
        epoch,
        () => _uploader.upload(request),
      );
      if (!_session.isCurrent(epoch)) {
        return AccountAddOutcome.uploadedToCloud;
      }

      await _local.insertUploadedTrack(
        uploaded,
        localAudioPath: null,
        localArtworkPath: null,
        contentIdentity: '${preview.source.name}:${preview.id}',
        mediaSourceType: preview.source.name,
        mediaSourceId: preview.id,
        mediaSourceUri: preview.originalUrl.isEmpty
            ? null
            : preview.originalUrl,
        fallbackArtworkUrl: preview.artworkUrl ?? activePreview.artworkUrl,
      );
      if (pendingTrackId != null && uploaded.id != pendingTrackId) {
        await _local.mergeTrackIntoWinner(
          duplicateTrackId: pendingTrackId,
          winnerTrackId: uploaded.id,
        );
      }
      await _queueLyricsById(uploaded.id);
      _onLibraryChanged?.call();
      return AccountAddOutcome.uploadedToCloud;
    } finally {
      _setOp(key, null);
      if (tempArtworkFile != null) {
        try {
          if (await tempArtworkFile.exists()) await tempArtworkFile.delete();
        } on Object {
          // Best-effort temp cleanup.
        }
      }
      if (!audioExistedBefore && downloadedAudioFullPath != null) {
        try {
          final stillReferenced = (await _tracks.getTracks()).any(
            (t) =>
                t.filePath == downloadedAudioRelName ||
                t.filePath == downloadedAudioFullPath,
          );
          if (!stillReferenced) {
            final file = File(downloadedAudioFullPath);
            if (await file.exists()) await file.delete();
          }
        } on Object {
          // Best-effort staged audio cleanup.
        }
      }
    }
  }

  /// `⬇` action: downloads an offline `.m4a` onto this device AND syncs it to
  /// the user's OwlSonic cloud account when signed in.
  Future<AccountDownloadOutcome> downloadToDevice(TrackPreview preview) async {
    final key = previewKey(preview);
    if (_operations.value.containsKey(key)) {
      return AccountDownloadOutcome.queuedDeviceDownload;
    }

    final existing = findLibraryMatch(await _tracks.getTracks(), preview);
    if (existing != null) {
      if (hasLocalFile(existing)) {
        return AccountDownloadOutcome.alreadyOnDevice;
      }
      if (existing.isCloudTrack && _offline != null) {
        _setOp(key, AccountTrackOp.downloadingOffline);
        try {
          await downloadCloudTrackToDevice(existing.id);
          return AccountDownloadOutcome.downloadedFromCloud;
        } finally {
          _setOp(key, null);
        }
      }
    }

    _setOp(key, AccountTrackOp.downloadingOffline);
    try {
      final result = await _addTrackUseCase.addResolved(
        ResolvedTrackInput.single(preview),
      );
      final added = result.firstTrack;
      if (added == null && result.failures.isNotEmpty) {
        throw result.failures.first.failure;
      }
      return AccountDownloadOutcome.queuedDeviceDownload;
    } finally {
      _setOp(key, null);
    }
  }

  /// Downloads an already-in-account cloud track (`filePath == null`) from R2
  /// onto this device for offline listening.
  Future<void> downloadCloudTrackToDevice(String trackId) async {
    final offline = _offline;
    if (offline == null) return;
    final opKey = cloudTrackOpKey(trackId);
    if (_operations.value.containsKey(opKey)) return;
    _setOp(opKey, AccountTrackOp.downloadingOffline);
    try {
      await offline.downloadTrack(trackId);
    } finally {
      _setOp(opKey, null);
    }
  }

  /// Ensures a locally downloaded track is also uploaded to the cloud account
  /// when signed in (used by `PostDownloadActions`).
  Future<void> syncDownloadedTrack(String trackId) async {
    final migration = _migration;
    if (migration == null || !isCloudSignedIn) return;
    await migration.uploadNow(trackId);
  }

  static String? _claimProviderWire(SourceType type) => switch (type) {
    SourceType.youtube => 'youtube',
    SourceType.soundcloud => 'soundcloud',
    SourceType.spotify => 'spotify',
    _ => null,
  };

  static Track _syntheticTrackForFallback(TrackPreview preview) => Track(
    id: 'stage-fallback:${preview.source.name}:${preview.id}',
    title: preview.title,
    artists: [
      if (preview.artist.trim().isNotEmpty)
        Artist(id: preview.artist, name: preview.artist),
    ],
    duration: preview.duration ?? Duration.zero,
    album: preview.album,
    imageUrl: preview.artworkUrl,
    addedAt: DateTime.fromMillisecondsSinceEpoch(0),
    source: Source(
      type: preview.source,
      originalUrl: preview.originalUrl,
      media: MediaLocator(
        type: preview.source,
        id: preview.id,
        url: preview.originalUrl,
      ),
    ),
  );

  Future<File?> _stageTempArtwork(String? url) async {
    if (url == null || url.trim().isEmpty) return null;
    final lower = url.toLowerCase();
    if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
      return null;
    }
    try {
      final response = await _dio.get<List<int>>(
        url,
        options: Options(responseType: ResponseType.bytes),
      );
      final bytes = response.data;
      final mime = response.headers
          .value(Headers.contentTypeHeader)
          ?.split(';')
          .first
          .trim()
          .toLowerCase();
      final ext = _artworkExtensions[mime] ?? 'jpg';
      if (bytes == null || bytes.isEmpty || bytes.length > _maxArtworkBytes) {
        return null;
      }
      final file = File(
        p.join(
          Directory.systemTemp.path,
          'owlsonic_stage_art_${_uuid.v4()}.$ext',
        ),
      );
      await file.writeAsBytes(bytes, flush: true);
      return file;
    } on Object catch (error, stackTrace) {
      await AppLogger.warning(
        'Could not stage artwork for cloud track add.',
        operation: 'owlsonic.account_add.artwork',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }
}
