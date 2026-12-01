import 'dart:async';

import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:owlsonic/core/services/cloud/account_track_service.dart';
import 'package:owlsonic/core/services/playback/catalog_preview_candidates.dart';
import 'package:owlsonic/core/services/playback/search_preview_launcher.dart';
import 'package:owlsonic/layers/domain/entities/album_details.dart';
import 'package:owlsonic/layers/domain/entities/artist_catalog_details.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/repositories/album_lookup_repository.dart';
import 'package:owlsonic/layers/domain/repositories/owlsonic2_ports.dart';
import 'package:owlsonic/layers/domain/repositories/search_source.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';

enum AlbumLoadStatus { loading, ready, notFound, failed }

class AlbumState extends Equatable {
  const AlbumState({
    this.status = AlbumLoadStatus.loading,
    this.album,
    this.preparingTrackId,
    this.savingTrackId,
    this.downloadingTrackId,
    this.savedTrackIds = const {},
  });

  final AlbumLoadStatus status;
  final AlbumDetails? album;
  final String? preparingTrackId;
  final String? savingTrackId;
  final String? downloadingTrackId;
  final Set<String> savedTrackIds;

  AlbumState copyWith({
    AlbumLoadStatus? status,
    AlbumDetails? album,
    String? preparingTrackId,
    bool clearPreparing = false,
    String? savingTrackId,
    bool clearSaving = false,
    String? downloadingTrackId,
    bool clearDownloading = false,
    Set<String>? savedTrackIds,
  }) => AlbumState(
    status: status ?? this.status,
    album: album ?? this.album,
    preparingTrackId: clearPreparing
        ? null
        : (preparingTrackId ?? this.preparingTrackId),
    savingTrackId: clearSaving ? null : (savingTrackId ?? this.savingTrackId),
    downloadingTrackId: clearDownloading
        ? null
        : (downloadingTrackId ?? this.downloadingTrackId),
    savedTrackIds: savedTrackIds ?? this.savedTrackIds,
  );

  @override
  List<Object?> get props => [
    status,
    album,
    preparingTrackId,
    savingTrackId,
    downloadingTrackId,
    savedTrackIds,
  ];
}

class AlbumCubit extends Cubit<AlbumState> {
  AlbumCubit({
    required AlbumLookupRepository lookup,
    Track? seedTrack,
    ArtistAlbumSummary? albumSummary,
    SearchPreviewLauncher? previewLauncher,
    SearchSource? searchSource,
    ExternalLibraryPort? externalLibrary,
    AccountTrackService? accountService,
    TrackRepository? trackRepository,
  }) : _lookup = lookup,
       _seedTrack = seedTrack,
       _albumSummary = albumSummary,
       _previewLauncher = previewLauncher,
       _searchSource = searchSource,
       _accountService = accountService,
       _trackRepository = trackRepository,
       super(const AlbumState()) {
    _trackChangesSub = _trackRepository?.watchChanges().listen(
      (_) {
        if (!isClosed) unawaited(_syncLibraryMatches());
      },
      onError: (_, _) {},
    );
  }

  final AlbumLookupRepository _lookup;
  final Track? _seedTrack;
  final ArtistAlbumSummary? _albumSummary;
  final SearchPreviewLauncher? _previewLauncher;
  final SearchSource? _searchSource;
  final AccountTrackService? _accountService;
  final TrackRepository? _trackRepository;
  StreamSubscription<void>? _trackChangesSub;

  final Map<String, List<TrackPreview>> _resolvedPreviewCache = {};
  int _playGeneration = 0;
  int _queueFillGen = 0;

  Track? get seedTrack => _seedTrack;

  @override
  Future<void> close() async {
    await _trackChangesSub?.cancel();
    return super.close();
  }

  Future<void> _syncLibraryMatches() async {
    final repo = _trackRepository;
    final album = state.album;
    if (repo == null || album == null || isClosed) return;
    try {
      final allTracks = await repo.getTracks();
      if (isClosed || state.album == null) return;
      final current = state.album!;
      final updatedTracks = [
        for (final item in current.tracks)
          () {
            final match = AccountTrackService.findLibraryMatch(
              allTracks,
              _syntheticPreview(item, current),
            );
            return match == null
                ? item.copyWith(clearLocalTrack: true)
                : item.copyWith(localTrack: match);
          }(),
      ];
      emit(
        state.copyWith(
          album: AlbumDetails(
            id: current.id,
            title: current.title,
            artist: current.artist,
            tracks: updatedTracks,
            artworkUrl: current.artworkUrl,
            releaseYear: current.releaseYear,
            seedTrackId: current.seedTrackId,
          ),
        ),
      );
    } on Object {
      // Best-effort reactive refresh.
    }
  }

  static TrackPreview _syntheticPreview(
    AlbumTrackItem item,
    AlbumDetails album,
  ) => TrackPreview(
    id: item.id,
    title: item.title,
    artist: item.artist,
    album: album.title,
    duration: item.duration,
    artworkUrl: album.artworkUrl,
    year: album.releaseYear,
    source: SourceType.unknown,
    originalUrl: '',
    urlFile: '',
  );

  Future<void> load() async {
    emit(state.copyWith(status: AlbumLoadStatus.loading));
    try {
      final details = _albumSummary != null
          ? await _lookup.resolveBySummary(_albumSummary)
          : (_seedTrack != null
                ? await _lookup.resolveForTrack(_seedTrack)
                : null);
      if (isClosed) return;
      if (details == null || details.tracks.isEmpty) {
        emit(state.copyWith(status: AlbumLoadStatus.notFound));
        return;
      }
      emit(state.copyWith(status: AlbumLoadStatus.ready, album: details));
      await _syncLibraryMatches();
      if (isClosed) return;
      final activeAlbum = state.album ?? details;
      final firstOnline = activeAlbum.tracks
          .where((t) => t.localTrack == null || !t.localTrack!.isReadyToPlay)
          .firstOrNull;
      if (firstOnline != null) {
        warmTrack(firstOnline);
      }
    } on Object {
      if (isClosed) return;
      emit(state.copyWith(status: AlbumLoadStatus.failed));
    }
  }

  /// Pre-warms the stream handle for [item] (e.g. on hover or album open) so
  /// clicking Play starts instantaneously.
  void warmTrack(AlbumTrackItem item) {
    if (item.localTrack != null && item.localTrack!.isReadyToPlay) return;
    final launcher = _previewLauncher;
    final album = state.album;
    if (launcher == null || album == null) return;
    unawaited(() async {
      final fast = await _resolveFastCandidates(item, album);
      if (isClosed || fast.isEmpty) return;
      launcher.warm(fast.first);
    }());
  }

  /// Resolves a playable [Track] for [item] without downloading anything.
  Future<SearchPreviewLaunch> prepareTrackPlayback(AlbumTrackItem item) async {
    if (item.localTrack != null && item.localTrack!.isReadyToPlay) {
      return SearchPreviewLaunch(item.localTrack, 'local');
    }
    final launcher = _previewLauncher;
    final album = state.album;
    if (launcher == null || album == null) {
      return const SearchPreviewLaunch(null, null);
    }

    final gen = ++_playGeneration;
    emit(state.copyWith(preparingTrackId: item.id));
    try {
      final triedKeys = <String>{};
      final fastCandidates = await _resolveFastCandidates(item, album);
      if (isClosed || gen != _playGeneration) {
        return const SearchPreviewLaunch(null, null);
      }
      for (final candidate in fastCandidates.take(2)) {
        if (!_isConfidentFastCandidate(candidate, item)) continue;
        triedKeys.add('${candidate.source.name}:${candidate.id}');
        final launch = await launcher.prepare(candidate);
        if (isClosed || gen != _playGeneration) {
          return const SearchPreviewLaunch(null, null);
        }
        if (launch.track != null) return launch;
      }

      final fullCandidates = await _resolvePreviewCandidates(item, album);
      if (fullCandidates.isEmpty || isClosed || gen != _playGeneration) {
        return const SearchPreviewLaunch(null, null);
      }
      for (final candidate in fullCandidates) {
        if (!triedKeys.add('${candidate.source.name}:${candidate.id}')) {
          continue;
        }
        if (isClosed || gen != _playGeneration) {
          return const SearchPreviewLaunch(null, null);
        }
        final launch = await launcher.prepare(candidate);
        if (isClosed || gen != _playGeneration) {
          return const SearchPreviewLaunch(null, null);
        }
        if (launch.track != null) {
          return launch;
        }
      }
      return const SearchPreviewLaunch(null, null);
    } on Object {
      return const SearchPreviewLaunch(null, null);
    } finally {
      if (!isClosed && gen == _playGeneration) {
        emit(state.copyWith(clearPreparing: true));
      }
    }
  }

  /// Resolves [following] album tracks in order in the background (without
  /// touching the UI spinner) and hands each playable [Track] to [onResolved]
  /// while [isStillActive] remains true.
  Future<void> enqueueFollowingTracks({
    required List<AlbumTrackItem> following,
    required bool Function() isStillActive,
    required void Function(Track track) onResolved,
    int maxTracks = 20,
  }) async {
    final album = state.album;
    if (album == null || following.isEmpty) return;
    final gen = ++_queueFillGen;
    await Future<void>.delayed(const Duration(milliseconds: 250));
    var appended = 0;
    for (final item in following) {
      if (appended >= maxTracks || gen != _queueFillGen || !isStillActive()) {
        return;
      }
      final track = await _resolveSilently(item, album);
      if (gen != _queueFillGen || !isStillActive()) return;
      if (track != null) {
        onResolved(track);
        appended++;
      }
    }
  }

  Future<Track?> _resolveSilently(
    AlbumTrackItem item,
    AlbumDetails album,
  ) async {
    if (item.localTrack != null && item.localTrack!.isReadyToPlay) {
      return item.localTrack;
    }
    final launcher = _previewLauncher;
    if (launcher == null) return null;
    try {
      final triedKeys = <String>{};
      final fastCandidates = await _resolveFastCandidates(item, album);
      for (final candidate in fastCandidates.take(2)) {
        if (!_isConfidentFastCandidate(candidate, item)) continue;
        triedKeys.add('${candidate.source.name}:${candidate.id}');
        final launch = await launcher.prepare(candidate);
        if (launch.track != null) return launch.track;
      }
      final fullCandidates = await _resolvePreviewCandidates(item, album);
      for (final candidate in fullCandidates) {
        if (!triedKeys.add('${candidate.source.name}:${candidate.id}')) {
          continue;
        }
        final launch = await launcher.prepare(candidate);
        if (launch.track != null) return launch.track;
      }
      return null;
    } on Object {
      return null;
    }
  }

  static bool _isConfidentFastCandidate(
    TrackPreview candidate,
    AlbumTrackItem item,
  ) {
    final targetMs = item.duration.inMilliseconds;
    final candMs = candidate.duration?.inMilliseconds ?? 0;
    if (targetMs > 0 && candMs > 0 && (candMs - targetMs).abs() > 12000) {
      return false;
    }
    return true;
  }

  Future<TrackPreview?> _pickBestPreview(
    AlbumTrackItem item,
    AlbumDetails album,
  ) async {
    final fast = await _resolveFastCandidates(item, album);
    for (final c in fast) {
      if (_isConfidentFastCandidate(c, item)) return c;
    }
    final full = await _resolvePreviewCandidates(item, album);
    return full.firstOrNull;
  }

  /// `+` action: adds [item] to the user's OwlSonic cloud account (`0 MB` kept
  /// on local disk).
  Future<bool> addTrackToAccount(AlbumTrackItem item) async {
    final service = _accountService;
    final album = state.album;
    if (service == null || album == null) return false;
    if (item.isInLibrary) return true;

    emit(state.copyWith(savingTrackId: item.id));
    try {
      final preview = await _pickBestPreview(item, album);
      if (preview == null) return false;
      await service.addToAccount(preview);
      await _syncLibraryMatches();
      return true;
    } on Object {
      return false;
    } finally {
      if (!isClosed) emit(state.copyWith(clearSaving: true));
    }
  }

  /// `⬇` action: downloads an offline `.m4a` copy onto this device AND syncs it
  /// to the user's cloud account.
  Future<bool> downloadTrackToDevice(
    AlbumTrackItem item, {
    Track? matchedTrack,
  }) async {
    final service = _accountService;
    final album = state.album;
    if (service == null || album == null) return false;
    final local = matchedTrack ?? item.localTrack;
    if (local != null && AccountTrackService.hasLocalFile(local)) return true;

    emit(state.copyWith(downloadingTrackId: item.id));
    try {
      if (local != null && local.isCloudTrack) {
        await service.downloadCloudTrackToDevice(local.id);
        await _syncLibraryMatches();
        return true;
      }
      final preview = await _pickBestPreview(item, album);
      if (preview == null) return false;
      await service.downloadToDevice(preview);
      await _syncLibraryMatches();
      return true;
    } on Object {
      return false;
    } finally {
      if (!isClosed) emit(state.copyWith(clearDownloading: true));
    }
  }

  Future<List<TrackPreview>> _resolveFastCandidates(
    AlbumTrackItem item,
    AlbumDetails album,
  ) async {
    final cached = _resolvedPreviewCache[item.id];
    if (cached != null) return cached;
    final source = _searchSource;
    if (source == null) return const [];

    final query = '${item.artist} ${item.title}'.trim();
    try {
      final results = await source.searchFastTrack(query);
      if (results.isEmpty) return const [];
      final ranked = rankPreviewCandidates(
        results,
        title: item.title,
        artist: item.artist,
        duration: item.duration,
      );
      return [
        for (final picked in ranked)
          picked.copyWith(
            title: item.title,
            artist: item.artist,
            album: album.title,
            artworkUrl: album.artworkUrl ?? picked.artworkUrl,
            year: album.releaseYear,
          ),
      ];
    } on Object {
      return const [];
    }
  }

  Future<List<TrackPreview>> _resolvePreviewCandidates(
    AlbumTrackItem item,
    AlbumDetails album,
  ) async {
    final cached = _resolvedPreviewCache[item.id];
    if (cached != null) return cached;
    final source = _searchSource;
    if (source == null) return const [];

    final query = '${item.artist} ${item.title}'.trim();
    try {
      final results = await source.searchExternal(query);
      if (results.isEmpty) return const [];
      final ranked = rankPreviewCandidates(
        results,
        title: item.title,
        artist: item.artist,
        duration: item.duration,
      );
      final enriched = [
        for (final picked in ranked)
          picked.copyWith(
            title: item.title,
            artist: item.artist,
            album: album.title,
            artworkUrl: album.artworkUrl ?? picked.artworkUrl,
            year: album.releaseYear,
          ),
      ];
      _resolvedPreviewCache[item.id] = enriched;
      return enriched;
    } on Object {
      return const [];
    }
  }
}
