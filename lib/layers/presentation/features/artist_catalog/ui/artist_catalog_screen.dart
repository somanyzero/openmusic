import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:owlsonic/core/app_router/app_router_names.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/layout/app_layout.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/core/services/cloud/account_track_service.dart';
import 'package:owlsonic/layers/domain/entities/album_details.dart';
import 'package:owlsonic/layers/domain/entities/artist_catalog_details.dart';
import 'package:owlsonic/layers/domain/entities/download_track_task.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/presentation/features/album/ui/album_screen.dart';
import 'package:owlsonic/layers/presentation/features/artist_catalog/bloc/artist_catalog_cubit.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/features/track/bloc/track/track_bloc.dart';
import 'package:owlsonic/layers/presentation/shared/blocs/download_status/download_status_cubit.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/cached_image.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/snackbars/custom_snack_bar.dart';

void openArtistForTrack(BuildContext context, Track track) {
  final primary = track.artists.map((a) => a.name).firstOrNull;
  context.pushNamed(
    AppRouterNames.artistCatalog,
    queryParameters: {
      if (primary != null && primary.isNotEmpty) 'artist': primary,
      'seed': track.id,
    },
    extra: ArtistCatalogRouteArgs(artistName: primary, seedTrack: track),
  );
}

void openArtistByName(
  BuildContext context,
  String artistName, {
  Track? seedTrack,
}) {
  context.pushNamed(
    AppRouterNames.artistCatalog,
    queryParameters: {
      'artist': artistName,
      if (seedTrack != null) 'seed': seedTrack.id,
    },
    extra: ArtistCatalogRouteArgs(artistName: artistName, seedTrack: seedTrack),
  );
}

class ArtistCatalogScreen extends StatelessWidget {
  const ArtistCatalogScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final canAddActions = getIt.isRegistered<AccountTrackService>();

    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        backgroundColor: AppColors.bg,
        scrolledUnderElevation: 0,
        leading: IconButton(
          key: const ValueKey('artist-catalog-back-button'),
          icon: const Icon(Icons.arrow_back, color: AppColors.textSub),
          onPressed: () => context.canPop()
              ? context.pop()
              : context.goNamed(AppRouterNames.library),
        ),
        title: Text(context.tr('artist.title'), style: AppText.bodyM),
      ),
      body: SafeArea(
        child: BlocBuilder<ArtistCatalogCubit, ArtistCatalogState>(
          builder: (context, state) {
            return switch (state.status) {
              ArtistCatalogLoadStatus.loading => const Center(
                key: ValueKey('artist-catalog-loading'),
                child: CircularProgressIndicator(
                  color: AppColors.accent,
                  strokeWidth: 1.5,
                ),
              ),
              ArtistCatalogLoadStatus.notFound => _ArtistStatusView(
                icon: Icons.person_outline_rounded,
                message: context.tr('artist.notFound'),
              ),
              ArtistCatalogLoadStatus.failed => _ArtistStatusView(
                icon: Icons.error_outline_rounded,
                message: context.tr('artistCatalog.loadFailed'),
                onRetry: context.read<ArtistCatalogCubit>().load,
              ),
              ArtistCatalogLoadStatus.ready => _ArtistCatalogBody(
                artist: state.artist!,
                preparingTrackId: state.preparingTrackId,
                savingTrackId: state.savingTrackId,
                downloadingTrackId: state.downloadingTrackId,
                canAddActions: canAddActions,
              ),
            };
          },
        ),
      ),
    );
  }
}

class _ArtistStatusView extends StatelessWidget {
  const _ArtistStatusView({
    required this.icon,
    required this.message,
    this.onRetry,
  });

  final IconData icon;
  final String message;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 36, color: AppColors.muted),
            const SizedBox(height: 14),
            Text(message, style: AppText.bodyM, textAlign: TextAlign.center),
            if (onRetry != null) ...[
              const SizedBox(height: 12),
              TextButton(
                onPressed: onRetry,
                child: Text(context.tr('common.retry')),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ArtistCatalogBody extends StatefulWidget {
  const _ArtistCatalogBody({
    required this.artist,
    required this.preparingTrackId,
    required this.savingTrackId,
    required this.downloadingTrackId,
    required this.canAddActions,
  });

  final ArtistCatalogDetails artist;
  final String? preparingTrackId;
  final String? savingTrackId;
  final String? downloadingTrackId;
  final bool canAddActions;

  @override
  State<_ArtistCatalogBody> createState() => _ArtistCatalogBodyState();
}

class _ArtistCatalogBodyState extends State<_ArtistCatalogBody> {
  bool _showAllPopular = false;

  Future<void> _playPopularItem(
    BuildContext context,
    AlbumTrackItem item,
  ) async {
    final cubit = context.read<ArtistCatalogCubit>();
    final playerBloc = context.read<PlayerBloc>();

    if (item.localTrack != null && item.localTrack!.isReadyToPlay) {
      final readyTracks = widget.artist.libraryTracks
          .where((t) => t.isReadyToPlay)
          .toList();
      final queue = readyTracks.isEmpty ? [item.localTrack!] : readyTracks;
      playerBloc.add(PlayerQueueSet(queue, startTrack: item.localTrack!));
      return;
    }

    final launch = await cubit.prepareTrackPlayback(item);
    if (!context.mounted) return;
    final playable = launch.track;
    if (playable == null) {
      CustomSnackBar.error(context, context.tr('search.noDirectStream'));
      return;
    }
    playerBloc.add(PlayerQueueSet([playable], startTrack: playable));
    final popular = widget.artist.popularTracks;
    final idx = popular.indexWhere((t) => t.id == item.id);
    if (idx >= 0 && idx + 1 < popular.length) {
      final following = popular.sublist(idx + 1);
      final anchorId = playable.id;
      cubit.enqueueFollowingTracks(
        following: following,
        isStillActive: () =>
            !playerBloc.isClosed &&
            playerBloc.state.queue.any((t) => t.id == anchorId),
        onResolved: (track) => playerBloc.add(PlayerTracksAppended([track])),
      );
    }
  }

  Future<void> _addPopularToAccount(
    BuildContext context,
    AlbumTrackItem item,
  ) async {
    final ok = await context.read<ArtistCatalogCubit>().addTrackToAccount(item);
    if (!context.mounted) return;
    if (ok) {
      CustomSnackBar.success(
        context,
        context.tr(
          'library.addedToAccountToast',
          namedArgs: {'title': item.title},
        ),
      );
    } else {
      CustomSnackBar.error(context, context.tr('album.saveFailed'));
    }
  }

  Future<void> _downloadPopularToDevice(
    BuildContext context,
    AlbumTrackItem item,
    Track? matchedTrack,
  ) async {
    CustomSnackBar.info(
      context,
      context.tr('library.downloadingToast', namedArgs: {'title': item.title}),
    );
    final ok = await context.read<ArtistCatalogCubit>().downloadTrackToDevice(
      item,
      matchedTrack: matchedTrack,
    );
    if (!context.mounted) return;
    if (!ok) {
      CustomSnackBar.error(context, context.tr('album.saveFailed'));
    }
  }

  @override
  Widget build(BuildContext context) {
    final desktop = AppLayout.isDesktopPlatform;
    final padH = desktop ? 28.0 : 16.0;
    final artist = widget.artist;
    final playerState = context.watch<PlayerBloc>().state;
    final currentTrack = playerState.currentTrack;
    final trackBloc = context.watch<TrackBloc?>();
    final libraryTracks = switch (trackBloc?.state) {
      TrackLoaded(:final tracks) => tracks,
      _ => const <Track>[],
    };
    final downloadTasks =
        context.watch<DownloadStatusCubit?>()?.state ??
        const <String, DownloadTrackTask>{};

    final studioAlbums = artist.albums.where((a) => !a.isSingle).toList();
    final singlesAndEps = artist.albums.where((a) => a.isSingle).toList();
    final visiblePopular = _showAllPopular
        ? artist.popularTracks
        : artist.popularTracks.take(6).toList();

    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(
          child: _ArtistCatalogHeader(
            artist: artist,
            desktop: desktop,
            onPlayTop: () {
              final first = artist.popularTracks.firstOrNull;
              if (first != null) {
                _playPopularItem(context, first);
              } else if (artist.libraryTracks.isNotEmpty) {
                context.read<PlayerBloc>().add(
                  PlayerQueueSet(artist.libraryTracks),
                );
              }
            },
            onStartWave: artist.localArtistId == null
                ? null
                : () => context.read<PlayerBloc>().add(
                    PlayerArtistWaveStarted(
                      artistId: artist.localArtistId!,
                      artistName: artist.name,
                      imageUrl: artist.imageUrl,
                    ),
                  ),
          ),
        ),

        // 1. Popular tracks (streamable without downloading)
        if (artist.popularTracks.isNotEmpty) ...[
          SliverPadding(
            padding: EdgeInsets.fromLTRB(padH, 12, padH, 8),
            sliver: SliverToBoxAdapter(
              child: Row(
                children: [
                  Text(
                    context.tr('artistCatalog.popularTracks').toUpperCase(),
                    style: AppText.label,
                  ),
                  const Spacer(),
                  if (artist.popularTracks.length > 6)
                    TextButton(
                      onPressed: () =>
                          setState(() => _showAllPopular = !_showAllPopular),
                      child: Text(
                        context.tr(
                          _showAllPopular
                              ? 'artistCatalog.showLess'
                              : 'owl2.home.showMore',
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          SliverPadding(
            padding: EdgeInsets.symmetric(horizontal: padH),
            sliver: SliverList.builder(
              itemCount: visiblePopular.length,
              itemBuilder: (context, index) {
                final item = visiblePopular[index];
                final matched =
                    item.localTrack ??
                    (libraryTracks.isEmpty
                        ? null
                        : AccountTrackService.findLibraryMatch(
                            libraryTracks,
                            TrackPreview(
                              id: item.id,
                              title: item.title,
                              artist: item.artist,
                              duration: item.duration,
                              source: SourceType.unknown,
                              originalUrl: '',
                              urlFile: '',
                            ),
                          ));
                final inLibrary = matched != null;
                final hasLocalFile =
                    matched != null &&
                    AccountTrackService.hasLocalFile(matched);
                final activeTask = matched == null
                    ? null
                    : downloadTasks[matched.id];
                final taskDownloading =
                    activeTask != null &&
                    (activeTask.status == DownloadStatus.queued ||
                        activeTask.status == DownloadStatus.downloading);
                final isCurrent =
                    currentTrack != null &&
                    ((matched != null && currentTrack.id == matched.id) ||
                        currentTrack.title.toLowerCase().trim() ==
                            item.title.toLowerCase().trim());
                return _ArtistPopularRow(
                  key: ValueKey('artist-popular-${item.id}'),
                  item: item,
                  rank: index + 1,
                  isCurrent: isCurrent,
                  isPlaying: isCurrent && playerState.isPlaying,
                  isPreparing: widget.preparingTrackId == item.id,
                  isAdding: widget.savingTrackId == item.id,
                  isDownloading:
                      widget.downloadingTrackId == item.id || taskDownloading,
                  inLibrary: inLibrary,
                  hasLocalFile: hasLocalFile,
                  canAddActions: widget.canAddActions,
                  onTap: () => _playPopularItem(context, item),
                  onAddAccount: () => _addPopularToAccount(context, item),
                  onDownloadDevice: () =>
                      _downloadPopularToDevice(context, item, matched),
                );
              },
            ),
          ),
        ],

        // 2. Studio Albums
        if (studioAlbums.isNotEmpty) ...[
          SliverPadding(
            padding: EdgeInsets.fromLTRB(padH, 24, padH, 12),
            sliver: SliverToBoxAdapter(
              child: Text(
                context.tr('artistCatalog.albumsSection').toUpperCase(),
                style: AppText.label,
              ),
            ),
          ),
          SliverToBoxAdapter(
            child: _AlbumGridOrStrip(
              albums: studioAlbums,
              desktop: desktop,
              padH: padH,
            ),
          ),
        ],

        // 3. Singles & EPs
        if (singlesAndEps.isNotEmpty) ...[
          SliverPadding(
            padding: EdgeInsets.fromLTRB(padH, 24, padH, 12),
            sliver: SliverToBoxAdapter(
              child: Text(
                context.tr('artistCatalog.singlesSection').toUpperCase(),
                style: AppText.label,
              ),
            ),
          ),
          SliverToBoxAdapter(
            child: _AlbumGridOrStrip(
              albums: singlesAndEps,
              desktop: desktop,
              padH: padH,
            ),
          ),
        ],

        // 4. Already in user's Library
        if (artist.libraryTracks.isNotEmpty) ...[
          SliverPadding(
            padding: EdgeInsets.fromLTRB(padH, 28, padH, 8),
            sliver: SliverToBoxAdapter(
              child: Text(
                context.tr('artistCatalog.inYourLibrary').toUpperCase(),
                style: AppText.label,
              ),
            ),
          ),
          SliverPadding(
            padding: EdgeInsets.symmetric(horizontal: padH),
            sliver: SliverList.builder(
              itemCount: artist.libraryTracks.length,
              itemBuilder: (context, index) {
                final track = artist.libraryTracks[index];
                final isCurrent = currentTrack?.id == track.id;
                final dur = track.duration;
                final durText = dur > Duration.zero
                    ? '${dur.inMinutes}:${(dur.inSeconds % 60).toString().padLeft(2, '0')}'
                    : '—';
                return ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(AppRadius.s),
                  ),
                  leading: ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: CachedImage(url: track.imageUrl, size: 40),
                  ),
                  title: Text(
                    track.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.bodyM.copyWith(
                      color: isCurrent ? AppColors.accent : AppColors.text,
                    ),
                  ),
                  subtitle: track.album != null && track.album!.isNotEmpty
                      ? Text(
                          track.album!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppText.bodyXS,
                        )
                      : null,
                  trailing: Text(durText, style: AppText.bodyS),
                  onTap: () => context.read<PlayerBloc>().add(
                    PlayerQueueSet(artist.libraryTracks, startTrack: track),
                  ),
                );
              },
            ),
          ),
        ],

        const SliverToBoxAdapter(child: SizedBox(height: 40)),
      ],
    );
  }
}

class _ArtistCatalogHeader extends StatelessWidget {
  const _ArtistCatalogHeader({
    required this.artist,
    required this.desktop,
    required this.onPlayTop,
    this.onStartWave,
  });

  final ArtistCatalogDetails artist;
  final bool desktop;
  final VoidCallback onPlayTop;
  final VoidCallback? onStartWave;

  @override
  Widget build(BuildContext context) {
    final avatarSize = desktop ? 164.0 : 136.0;
    final metaParts = <String>[
      if (artist.genre != null && artist.genre!.isNotEmpty) artist.genre!,
      if (artist.albums.isNotEmpty)
        context.tr(
          'artistCatalog.releaseCount',
          namedArgs: {'count': '${artist.albums.length}'},
        ),
      if (artist.libraryTracks.isNotEmpty)
        context.tr(
          'artistCatalog.savedCount',
          namedArgs: {'count': '${artist.libraryTracks.length}'},
        ),
    ];

    final avatar = Container(
      width: avatarSize,
      height: avatarSize,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: AppColors.surface2,
        border: Border.all(color: AppColors.border),
      ),
      child: ClipOval(
        child: CachedImage(
          url: artist.imageUrl,
          size: avatarSize,
          fallback: const Icon(
            Icons.person_rounded,
            size: 52,
            color: AppColors.muted,
          ),
        ),
      ),
    );

    final info = Column(
      crossAxisAlignment: desktop
          ? CrossAxisAlignment.start
          : CrossAxisAlignment.center,
      children: [
        Text(
          context.tr('artist.title').toUpperCase(),
          style: AppText.label.copyWith(color: AppColors.accent),
        ),
        const SizedBox(height: 6),
        Text(
          artist.name,
          style: desktop ? AppText.display1 : AppText.display2,
          textAlign: desktop ? TextAlign.left : TextAlign.center,
        ),
        if (metaParts.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(
            metaParts.join(' · '),
            style: AppText.bodyS.copyWith(color: AppColors.textSub),
          ),
        ],
        const SizedBox(height: 16),
        Wrap(
          spacing: 10,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            FilledButton.icon(
              key: const ValueKey('artist-catalog-play'),
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.accent,
                foregroundColor: Colors.black,
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 12,
                ),
              ),
              onPressed: onPlayTop,
              icon: const Icon(Icons.play_arrow_rounded, size: 20),
              label: Text(
                context.tr('album.playAlbum'),
                style: AppText.bodyM.copyWith(
                  color: Colors.black,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (onStartWave != null)
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppColors.text,
                  backgroundColor: AppColors.surface2,
                  side: const BorderSide(color: AppColors.border),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                ),
                onPressed: onStartWave,
                icon: const Icon(Icons.waves_rounded, size: 18),
                label: Text(context.tr('waveSession.startWave')),
              ),
          ],
        ),
      ],
    );

    return Padding(
      padding: EdgeInsets.fromLTRB(
        desktop ? 28 : 20,
        12,
        desktop ? 28 : 20,
        16,
      ),
      child: desktop
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                avatar,
                const SizedBox(width: 24),
                Expanded(child: info),
              ],
            )
          : Column(children: [avatar, const SizedBox(height: 16), info]),
    );
  }
}

class _AlbumGridOrStrip extends StatelessWidget {
  const _AlbumGridOrStrip({
    required this.albums,
    required this.desktop,
    required this.padH,
  });

  final List<ArtistAlbumSummary> albums;
  final bool desktop;
  final double padH;

  @override
  Widget build(BuildContext context) {
    final cardWidth = desktop ? 168.0 : 144.0;
    return SizedBox(
      height: cardWidth + 62,
      child: ListView.separated(
        padding: EdgeInsets.symmetric(horizontal: padH),
        scrollDirection: Axis.horizontal,
        itemCount: albums.length,
        separatorBuilder: (_, _) => const SizedBox(width: 14),
        itemBuilder: (context, index) {
          final album = albums[index];
          return InkWell(
            key: ValueKey('artist-album-card-${album.id}'),
            borderRadius: BorderRadius.circular(AppRadius.m),
            onTap: () => openAlbumSummary(context, album),
            child: SizedBox(
              width: cardWidth,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: cardWidth,
                    height: cardWidth,
                    decoration: BoxDecoration(
                      color: AppColors.surface2,
                      borderRadius: BorderRadius.circular(AppRadius.m),
                      border: Border.all(color: AppColors.border),
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(AppRadius.m),
                      child: CachedImage(
                        url: album.artworkUrl,
                        size: cardWidth,
                        fallback: const Icon(
                          Icons.album_rounded,
                          size: 36,
                          color: AppColors.muted,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    album.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.bodyM.copyWith(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    [
                      if (album.releaseYear != null) '${album.releaseYear}',
                      context.tr(
                        album.isSingle
                            ? 'artistCatalog.singleBadge'
                            : 'album.label',
                      ),
                    ].join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.bodyXS.copyWith(color: AppColors.textSub),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class _ArtistPopularRow extends StatefulWidget {
  const _ArtistPopularRow({
    super.key,
    required this.item,
    required this.rank,
    required this.isCurrent,
    required this.isPlaying,
    required this.isPreparing,
    required this.isAdding,
    required this.isDownloading,
    required this.inLibrary,
    required this.hasLocalFile,
    required this.canAddActions,
    required this.onTap,
    required this.onAddAccount,
    required this.onDownloadDevice,
  });

  final AlbumTrackItem item;
  final int rank;
  final bool isCurrent;
  final bool isPlaying;
  final bool isPreparing;
  final bool isAdding;
  final bool isDownloading;
  final bool inLibrary;
  final bool hasLocalFile;
  final bool canAddActions;
  final VoidCallback onTap;
  final VoidCallback onAddAccount;
  final VoidCallback onDownloadDevice;

  @override
  State<_ArtistPopularRow> createState() => _ArtistPopularRowState();
}

class _ArtistPopularRowState extends State<_ArtistPopularRow> {
  bool _hovered = false;
  Timer? _warmTimer;

  @override
  void dispose() {
    _warmTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final dur = item.duration;
    final durLabel = dur > Duration.zero
        ? '${dur.inMinutes}:${(dur.inSeconds % 60).toString().padLeft(2, '0')}'
        : '—';

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) {
        setState(() => _hovered = true);
        _warmTimer?.cancel();
        _warmTimer = Timer(const Duration(milliseconds: 150), () {
          if (mounted) context.read<ArtistCatalogCubit>().warmTrack(item);
        });
      },
      onExit: (_) {
        _warmTimer?.cancel();
        setState(() => _hovered = false);
      },
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.s),
        onTap: widget.isPreparing ? null : widget.onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: _hovered || widget.isCurrent
                ? AppColors.surface2
                : Colors.transparent,
            borderRadius: BorderRadius.circular(AppRadius.s),
          ),
          child: Row(
            children: [
              SizedBox(
                width: 30,
                child: Center(
                  child: widget.isPreparing
                      ? const SizedBox(
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(
                            strokeWidth: 1.8,
                            color: AppColors.accent,
                          ),
                        )
                      : widget.isCurrent
                      ? Icon(
                          widget.isPlaying
                              ? Icons.equalizer_rounded
                              : Icons.play_arrow_rounded,
                          size: 18,
                          color: AppColors.accent,
                        )
                      : _hovered
                      ? const Icon(
                          Icons.play_arrow_rounded,
                          size: 18,
                          color: AppColors.text,
                        )
                      : Text(
                          '${widget.rank}',
                          style: AppText.bodyS.copyWith(color: AppColors.muted),
                        ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  item.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppText.bodyM.copyWith(
                    color: widget.isCurrent ? AppColors.accent : AppColors.text,
                  ),
                ),
              ),
              if (widget.canAddActions || widget.inLibrary) ...[
                IconButton(
                  key: ValueKey('artist-add-${item.id}'),
                  tooltip: context.tr(
                    widget.inLibrary
                        ? 'library.inLibrary'
                        : 'library.addToAccount',
                  ),
                  visualDensity: VisualDensity.compact,
                  onPressed: widget.isAdding || widget.inLibrary
                      ? null
                      : widget.onAddAccount,
                  icon: widget.isAdding
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 1.6,
                            color: AppColors.accent,
                          ),
                        )
                      : Icon(
                          widget.inLibrary
                              ? Icons.check_circle_rounded
                              : Icons.add_circle_outline_rounded,
                          size: 18,
                          color: widget.inLibrary
                              ? AppColors.accent
                              : AppColors.textSub,
                        ),
                ),
                if (widget.isDownloading)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 10),
                    child: SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 1.6,
                        color: AppColors.accent,
                      ),
                    ),
                  )
                else
                  Opacity(
                    opacity: _hovered || !AppLayout.isDesktopPlatform ? 1 : 0,
                    child: PopupMenuButton<String>(
                      key: ValueKey('artist-more-${item.id}'),
                      tooltip: context.tr('common.more'),
                      icon: const Icon(
                        Icons.more_horiz_rounded,
                        size: 18,
                        color: AppColors.textSub,
                      ),
                      onSelected: (value) {
                        if (value == 'download' && !widget.hasLocalFile) {
                          widget.onDownloadDevice();
                        }
                      },
                      itemBuilder: (context) => [
                        PopupMenuItem<String>(
                          value: 'download',
                          enabled: !widget.hasLocalFile,
                          child: Row(
                            children: [
                              Icon(
                                widget.hasLocalFile
                                    ? Icons.download_done_rounded
                                    : Icons.download_outlined,
                                size: 18,
                                color: widget.hasLocalFile
                                    ? AppColors.accent
                                    : AppColors.text,
                              ),
                              const SizedBox(width: 10),
                              Text(
                                context.tr(
                                  widget.hasLocalFile
                                      ? 'library.downloadedOffline'
                                      : 'library.downloadOffline',
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
              const SizedBox(width: 8),
              SizedBox(
                width: 48,
                child: Text(
                  durLabel,
                  textAlign: TextAlign.right,
                  style: AppText.bodyS.copyWith(color: AppColors.textSub),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
