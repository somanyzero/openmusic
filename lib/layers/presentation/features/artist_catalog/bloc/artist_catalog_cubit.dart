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
import 'package:owlsonic/layers/domain/repositories/artist_catalog_repository.dart';
import 'package:owlsonic/layers/domain/repositories/owlsonic2_ports.dart';
import 'package:owlsonic/layers/domain/repositories/search_source.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';

class ArtistCatalogRouteArgs {
  const ArtistCatalogRouteArgs({this.artistName, this.seedTrack});

  final String? artistName;
  final Track? seedTrack;
}

enum ArtistCatalogLoadStatus { loading, ready, notFound, failed }

class ArtistCatalogState extends Equatable {
  const ArtistCatalogState({
    this.status = ArtistCatalogLoadStatus.loading,
    this.artist,
    this.preparingTrackId,
    this.savingTrackId,
    this.downloadingTrackId,
    this.savedTrackIds = const {},
  });

  final ArtistCatalogLoadStatus status;
  final ArtistCatalogDetails? artist;
  final String? preparingTrackId;
  final String? savingTrackId;
  final String? downloadingTrackId;
  final Set<String> savedTrackIds;

  ArtistCatalogState copyWith({
    ArtistCatalogLoadStatus? status,
    ArtistCatalogDetails? artist,
    String? preparingTrackId,
    bool clearPreparing = false,
    String? savingTrackId,
    bool clearSaving = false,
    String? downloadingTrackId,
    bool clearDownloading = false,
    Set<String>? savedTrackIds,
  }) => ArtistCatalogState(
    status: status ?? this.status,
    artist: artist ?? this.artist,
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
    artist,
    preparingTrackId,
    savingTrackId,
    downloadingTrackId,
    savedTrackIds,
  ];
}

class ArtistCatalogCubit extends Cubit<ArtistCatalogState> {
  ArtistCatalogCubit({
    required ArtistCatalogRepository lookup,
    String? artistName,
    Track? seedTrack,
    SearchPreviewLauncher? previewLauncher,
    SearchSource? searchSource,
    ExternalLibraryPort? externalLibrary,
    AccountTrackService? accountService,
    TrackRepository? trackRepository,
  }) : _lookup = lookup,
       _artistName = artistName,
       _seedTrack = seedTrack,
       _previewLauncher = previewLauncher,
       _searchSource = searchSource,
       _accountService = accountService,
       _trackRepository = trackRepository,
       super(const ArtistCatalogState()) {
    _trackChangesSub = _trackRepository?.watchChanges().listen(
      (_) {
        if (!isClosed) unawaited(_syncLibraryMatches());
      },
      onError: (_, _) {},
    );
  }

  final ArtistCatalogRepository _lookup;
  final String? _artistName;
  final Track? _seedTrack;
  final SearchPreviewLauncher? _previewLauncher;
  final SearchSource? _searchSource;
  final AccountTrackService? _accountService;
  final TrackRepository? _trackRepository;
  StreamSubscription<void>? _trackChangesSub;

  final Map<String, List<TrackPreview>> _previewCache = {};
  int _playGen = 0;
  int _queueFillGen = 0;

  @override
  Future<void> close() async {
    await _trackChangesSub?.cancel();
    return super.close();
  }

  Future<void> _syncLibraryMatches() async {
    final repo = _trackRepository;
    final current = state.artist;
    if (repo == null || current == null || isClosed) return;
    try {
      final allTracks = await repo.getTracks();
      if (isClosed || state.artist == null) return;
      final active = state.artist!;
      final updatedPopular = [
        for (final item in active.popularTracks)
          () {
            final match = AccountTrackService.findLibraryMatch(
              allTracks,
              TrackPreview(
                id: item.id,
                title: item.title,
                artist: item.artist,
                duration: item.duration,
                artworkUrl: active.imageUrl,
                source: SourceType.unknown,
                originalUrl: '',
                urlFile: '',
              ),
            );
            return match == null
                ? item.copyWith(clearLocalTrack: true)
                : item.copyWith(localTrack: match);
          }(),
      ];
      final targetNorm = active.name.toLowerCase().trim();
      final updatedLib = allTracks
          .where(
            (t) =>
                t.artists.any((a) => a.name.toLowerCase().trim() == targetNorm),
          )
          .toList(growable: false);
      emit(
        state.copyWith(
          artist: ArtistCatalogDetails(
            id: active.id,
            name: active.name,
            imageUrl: active.imageUrl,
            genre: active.genre,
            popularTracks: updatedPopular,
            albums: active.albums,
            libraryTracks: updatedLib,
            localArtistId: active.localArtistId,
          ),
        ),
      );
    } on Object {
      // Best-effort reactive refresh.
    }
  }

  Future<void> load() async {
    emit(state.copyWith(status: ArtistCatalogLoadStatus.loading));
    try {
      final details = await _lookup.resolveArtist(
        artistName: _artistName,
        seedTrack: _seedTrack,
      );
      if (isClosed) return;
      if (details == null ||
          (details.popularTracks.isEmpty &&
              details.albums.isEmpty &&
              details.libraryTracks.isEmpty)) {
        emit(state.copyWith(status: ArtistCatalogLoadStatus.notFound));
        return;
      }
      emit(
        state.copyWith(status: ArtistCatalogLoadStatus.ready, artist: details),
      );
      await _syncLibraryMatches();
      if (isClosed) return;
      final activeArtist = state.artist ?? details;
      final firstOnline = activeArtist.popularTracks
          .where((t) => t.localTrack == null || !t.localTrack!.isReadyToPlay)
          .firstOrNull;
      if (firstOnline != null) {
        warmTrack(firstOnline);
      }
    } on Object {
      if (isClosed) return;
      emit(state.copyWith(status: ArtistCatalogLoadStatus.failed));
    }
  }

  void warmTrack(AlbumTrackItem item) {
    if (item.localTrack != null && item.localTrack!.isReadyToPlay) return;
    final launcher = _previewLauncher;
    final artist = state.artist;
    if (launcher == null || artist == null) return;
    unawaited(() async {
      final fast = await _resolveFastCandidates(item, artist);
      if (isClosed || fast.isEmpty) return;
      launcher.warm(fast.first);
    }());
  }

  Future<SearchPreviewLaunch> prepareTrackPlayback(AlbumTrackItem item) async {
    if (item.localTrack != null && item.localTrack!.isReadyToPlay) {
      return SearchPreviewLaunch(item.localTrack, 'local');
    }
    final launcher = _previewLauncher;
    final artist = state.artist;
    if (launcher == null || artist == null) {
      return const SearchPreviewLaunch(null, null);
    }

    final gen = ++_playGen;
    emit(state.copyWith(preparingTrackId: item.id));
    try {
      final triedKeys = <String>{};
      final fastCandidates = await _resolveFastCandidates(item, artist);
      if (isClosed || gen != _playGen) {
        return const SearchPreviewLaunch(null, null);
      }
      for (final candidate in fastCandidates.take(2)) {
        final targetMs = item.duration.inMilliseconds;
        final candMs = candidate.duration?.inMilliseconds ?? 0;
        if (targetMs > 0 && candMs > 0 && (candMs - targetMs).abs() > 12000) {
          continue;
        }
        triedKeys.add('${candidate.source.name}:${candidate.id}');
        final launch = await launcher.prepare(candidate);
        if (isClosed || gen != _playGen) {
          return const SearchPreviewLaunch(null, null);
        }
        if (launch.track != null) return launch;
      }

      final candidates = await _resolvePreviewCandidates(item, artist);
      if (candidates.isEmpty || isClosed || gen != _playGen) {
        return const SearchPreviewLaunch(null, null);
      }
      for (final candidate in candidates) {
        if (!triedKeys.add('${candidate.source.name}:${candidate.id}')) {
          continue;
        }
        if (isClosed || gen != _playGen) {
          return const SearchPreviewLaunch(null, null);
        }
        final launch = await launcher.prepare(candidate);
        if (isClosed || gen != _playGen) {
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
      if (!isClosed && gen == _playGen) {
        emit(state.copyWith(clearPreparing: true));
      }
    }
  }

  /// Resolves [following] tracks in order in the background (without touching
  /// the UI spinner) and hands each playable [Track] to [onResolved] while
  /// [isStillActive] remains true.
  Future<void> enqueueFollowingTracks({
    required List<AlbumTrackItem> following,
    required bool Function() isStillActive,
    required void Function(Track track) onResolved,
    int maxTracks = 15,
  }) async {
    final artist = state.artist;
    if (artist == null || following.isEmpty) return;
    final gen = ++_queueFillGen;
    // Allow the initial PlayerQueueSet to land before checking queue membership.
    await Future<void>.delayed(const Duration(milliseconds: 250));
    var appended = 0;
    for (final item in following) {
      if (appended >= maxTracks || gen != _queueFillGen || !isStillActive()) {
        return;
      }
      final track = await _resolveSilently(item, artist);
      if (gen != _queueFillGen || !isStillActive()) return;
      if (track != null) {
        onResolved(track);
        appended++;
      }
    }
  }

  Future<Track?> _resolveSilently(
    AlbumTrackItem item,
    ArtistCatalogDetails artist,
  ) async {
    if (item.localTrack != null && item.localTrack!.isReadyToPlay) {
      return item.localTrack;
    }
    final launcher = _previewLauncher;
    if (launcher == null) return null;
    try {
      final triedKeys = <String>{};
      final fastCandidates = await _resolveFastCandidates(item, artist);
      for (final candidate in fastCandidates.take(2)) {
        final targetMs = item.duration.inMilliseconds;
        final candMs = candidate.duration?.inMilliseconds ?? 0;
        if (targetMs > 0 && candMs > 0 && (candMs - targetMs).abs() > 12000) {
          continue;
        }
        triedKeys.add('${candidate.source.name}:${candidate.id}');
        final launch = await launcher.prepare(candidate);
        if (launch.track != null) return launch.track;
      }
      final candidates = await _resolvePreviewCandidates(item, artist);
      for (final candidate in candidates) {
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

  Future<TrackPreview?> _pickBestPreview(
    AlbumTrackItem item,
    ArtistCatalogDetails artist,
  ) async {
    final fast = await _resolveFastCandidates(item, artist);
    for (final c in fast) {
      final targetMs = item.duration.inMilliseconds;
      final candMs = c.duration?.inMilliseconds ?? 0;
      if (targetMs <= 0 || candMs <= 0 || (candMs - targetMs).abs() <= 12000) {
        return c;
      }
    }
    final full = await _resolvePreviewCandidates(item, artist);
    return full.firstOrNull;
  }

  /// `+` action: adds [item] to the user's cloud account (`0 MB` local).
  Future<bool> addTrackToAccount(AlbumTrackItem item) async {
    final service = _accountService;
    final artist = state.artist;
    if (service == null || artist == null) return false;
    if (item.isInLibrary) return true;

    emit(state.copyWith(savingTrackId: item.id));
    try {
      final preview = await _pickBestPreview(item, artist);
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
    final artist = state.artist;
    if (service == null || artist == null) return false;
    final local = matchedTrack ?? item.localTrack;
    if (local != null && AccountTrackService.hasLocalFile(local)) return true;

    emit(state.copyWith(downloadingTrackId: item.id));
    try {
      if (local != null && local.isCloudTrack) {
        await service.downloadCloudTrackToDevice(local.id);
        await _syncLibraryMatches();
        return true;
      }
      final preview = await _pickBestPreview(item, artist);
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
    ArtistCatalogDetails artist,
  ) async {
    final cached = _previewCache[item.id];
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
            artworkUrl: artist.imageUrl ?? picked.artworkUrl,
          ),
      ];
    } on Object {
      return const [];
    }
  }

  Future<List<TrackPreview>> _resolvePreviewCandidates(
    AlbumTrackItem item,
    ArtistCatalogDetails artist,
  ) async {
    final cached = _previewCache[item.id];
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
            artworkUrl: artist.imageUrl ?? picked.artworkUrl,
          ),
      ];
      _previewCache[item.id] = enriched;
      return enriched;
    } on Object {
      return const [];
    }
  }
}
