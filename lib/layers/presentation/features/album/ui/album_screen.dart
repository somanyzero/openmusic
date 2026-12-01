import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:owlsonic/core/app_router/app_router_names.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/layout/app_layout.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/domain/entities/album_details.dart';
import 'package:owlsonic/layers/domain/entities/artist.dart';
import 'package:owlsonic/layers/domain/entities/artist_catalog_details.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/core/services/cloud/account_track_service.dart';
import 'package:owlsonic/layers/domain/entities/download_track_task.dart';
import 'package:owlsonic/layers/presentation/features/album/bloc/album_cubit.dart';
import 'package:owlsonic/layers/presentation/features/artist_catalog/ui/artist_catalog_screen.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/features/track/bloc/track/track_bloc.dart';
import 'package:owlsonic/layers/presentation/shared/blocs/download_status/download_status_cubit.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/cached_image.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/snackbars/custom_snack_bar.dart';

void openAlbumForTrack(BuildContext context, Track track) {
  context.pushNamed(
    AppRouterNames.album,
    queryParameters: {'seed': track.id},
    extra: track,
  );
}

void openAlbumSummary(BuildContext context, ArtistAlbumSummary summary) {
  context.pushNamed(
    AppRouterNames.album,
    queryParameters: {'album': summary.id},
    extra: summary,
  );
}

class AlbumScreen extends StatelessWidget {
  const AlbumScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final canAddActions = getIt.isRegistered<AccountTrackService>();

    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        backgroundColor: AppColors.bg,
        scrolledUnderElevation: 0,
        leading: IconButton(
          key: const ValueKey('album-back-button'),
          icon: const Icon(Icons.arrow_back, color: AppColors.textSub),
          onPressed: () => context.canPop()
              ? context.pop()
              : context.goNamed(AppRouterNames.library),
        ),
        title: Text(context.tr('album.label'), style: AppText.bodyM),
      ),
      body: SafeArea(
        child: BlocBuilder<AlbumCubit, AlbumState>(
          builder: (context, state) {
            return switch (state.status) {
              AlbumLoadStatus.loading => const Center(
                key: ValueKey('album-loading'),
                child: CircularProgressIndicator(
                  color: AppColors.accent,
                  strokeWidth: 1.5,
                ),
              ),
              AlbumLoadStatus.notFound => _AlbumEmptyOrError(
                icon: Icons.album_outlined,
                message: context.tr('album.notFound'),
              ),
              AlbumLoadStatus.failed => _AlbumEmptyOrError(
                icon: Icons.error_outline_rounded,
                message: context.tr('album.loadFailed'),
                onRetry: context.read<AlbumCubit>().load,
              ),
              AlbumLoadStatus.ready => _AlbumBody(
                album: state.album!,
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

class _AlbumEmptyOrError extends StatelessWidget {
  const _AlbumEmptyOrError({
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

class _AlbumBody extends StatelessWidget {
  const _AlbumBody({
    required this.album,
    required this.preparingTrackId,
    required this.savingTrackId,
    required this.downloadingTrackId,
    required this.canAddActions,
  });

  final AlbumDetails album;
  final String? preparingTrackId;
  final String? savingTrackId;
  final String? downloadingTrackId;
  final bool canAddActions;

  Future<void> _playItem(BuildContext context, AlbumTrackItem item) async {
    final cubit = context.read<AlbumCubit>();
    final playerBloc = context.read<PlayerBloc>();

    if (item.localTrack != null && item.localTrack!.isReadyToPlay) {
      final readyTracks = album.tracks
          .map((t) => t.localTrack)
          .whereType<Track>()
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
    final tracks = album.tracks;
    final idx = tracks.indexWhere((t) => t.id == item.id);
    if (idx >= 0 && idx + 1 < tracks.length) {
      final following = tracks.sublist(idx + 1);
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

  Future<void> _addItemToAccount(
    BuildContext context,
    AlbumTrackItem item,
  ) async {
    final ok = await context.read<AlbumCubit>().addTrackToAccount(item);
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

  Future<void> _downloadItemToDevice(
    BuildContext context,
    AlbumTrackItem item,
    Track? matchedTrack,
  ) async {
    CustomSnackBar.info(
      context,
      context.tr('library.downloadingToast', namedArgs: {'title': item.title}),
    );
    final ok = await context.read<AlbumCubit>().downloadTrackToDevice(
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

    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(
          child: _AlbumHeader(
            album: album,
            desktop: desktop,
            onPlayAlbum: () {
              final first = album.tracks.firstOrNull;
              if (first != null) _playItem(context, first);
            },
          ),
        ),
        SliverPadding(
          padding: EdgeInsets.symmetric(
            horizontal: desktop ? 28 : 16,
            vertical: 8,
          ),
          sliver: SliverList.builder(
            itemCount: album.tracks.length,
            itemBuilder: (context, index) {
              final item = album.tracks[index];
              final matched =
                  item.localTrack ??
                  (libraryTracks.isEmpty
                      ? null
                      : AccountTrackService.findLibraryMatch(
                          libraryTracks,
                          _itemPreview(item, album),
                        ));
              final inLibrary = matched != null;
              final hasLocalFile =
                  matched != null && AccountTrackService.hasLocalFile(matched);
              final activeTask = matched == null
                  ? null
                  : downloadTasks[matched.id];
              final taskDownloading =
                  activeTask != null &&
                  (activeTask.status == DownloadStatus.queued ||
                      activeTask.status == DownloadStatus.downloading);
              final isSeed = matched != null && matched.id == album.seedTrackId;
              final isCurrent =
                  currentTrack != null &&
                  ((matched != null && currentTrack.id == matched.id) ||
                      (currentTrack.title.toLowerCase().trim() ==
                              item.title.toLowerCase().trim() &&
                          (currentTrack.album ?? '').toLowerCase().trim() ==
                              album.title.toLowerCase().trim()));
              return _AlbumTrackRow(
                key: ValueKey('album-track-${item.id}'),
                item: item,
                albumArtist: album.artist,
                isSeed: isSeed,
                isCurrent: isCurrent,
                isPlaying: isCurrent && playerState.isPlaying,
                isPreparing: preparingTrackId == item.id,
                isAdding: savingTrackId == item.id,
                isDownloading: downloadingTrackId == item.id || taskDownloading,
                inLibrary: inLibrary,
                hasLocalFile: hasLocalFile,
                canAddActions: canAddActions,
                onTap: () => _playItem(context, item),
                onAddAccount: () => _addItemToAccount(context, item),
                onDownloadDevice: () =>
                    _downloadItemToDevice(context, item, matched),
              );
            },
          ),
        ),
        const SliverToBoxAdapter(child: SizedBox(height: 36)),
      ],
    );
  }

  static TrackPreview _itemPreview(AlbumTrackItem item, AlbumDetails album) =>
      TrackPreview(
        id: item.id,
        title: item.title,
        artist: item.artist,
        album: album.title,
        duration: item.duration,
        source: SourceType.unknown,
        originalUrl: '',
        urlFile: '',
      );
}

class _AlbumHeader extends StatelessWidget {
  const _AlbumHeader({
    required this.album,
    required this.desktop,
    required this.onPlayAlbum,
  });

  final AlbumDetails album;
  final bool desktop;
  final VoidCallback onPlayAlbum;

  @override
  Widget build(BuildContext context) {
    final totalMinutes = album.totalDuration.inMinutes;
    final metaParts = <String>[
      if (album.releaseYear != null) '${album.releaseYear}',
      context.tr(
        'common.trackCount',
        namedArgs: {'count': '${album.tracks.length}'},
      ),
      if (totalMinutes > 0)
        context.tr(
          'album.minutesShort',
          namedArgs: {'minutes': '$totalMinutes'},
        ),
    ];
    final coverSize = desktop ? 184.0 : 148.0;

    final cover = Container(
      width: coverSize,
      height: coverSize,
      decoration: BoxDecoration(
        color: AppColors.surface2,
        borderRadius: BorderRadius.circular(AppRadius.m),
        border: Border.all(color: AppColors.border),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(AppRadius.m),
        child: CachedImage(
          url: album.artworkUrl,
          size: coverSize,
          fallback: const Icon(
            Icons.album_rounded,
            size: 48,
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
          context.tr('album.badge').toUpperCase(),
          style: AppText.label.copyWith(color: AppColors.accent),
        ),
        const SizedBox(height: 6),
        Text(
          album.title,
          style: desktop ? AppText.display1 : AppText.display2,
          textAlign: desktop ? TextAlign.left : TextAlign.center,
        ),
        const SizedBox(height: 6),
        InkWell(
          key: const ValueKey('album-artist-link'),
          borderRadius: BorderRadius.circular(6),
          onTap: () {
            final cubitSeed = context.read<AlbumCubit>().seedTrack;
            final validSeed =
                (cubitSeed != null && cubitSeed.title.trim().isNotEmpty)
                ? cubitSeed
                : (album.tracks.isNotEmpty
                      ? Track(
                          id: 'album-anchor:${album.id}',
                          title: album.tracks.first.title,
                          artists: [
                            Artist(id: album.artist, name: album.artist),
                          ],
                          album: album.title,
                          duration: album.tracks.first.duration,
                          addedAt: DateTime.fromMillisecondsSinceEpoch(0),
                          source: const Source(
                            type: SourceType.unknown,
                            originalUrl: '',
                          ),
                        )
                      : null);
            openArtistByName(context, album.artist, seedTrack: validSeed);
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    album.artist,
                    style: AppText.bodyL.copyWith(
                      color: AppColors.text,
                      decoration: TextDecoration.underline,
                      decorationColor: AppColors.muted,
                    ),
                    textAlign: desktop ? TextAlign.left : TextAlign.center,
                  ),
                ),
                const SizedBox(width: 4),
                const Icon(
                  Icons.chevron_right_rounded,
                  size: 16,
                  color: AppColors.muted,
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 4),
        Text(
          metaParts.join(' · '),
          style: AppText.bodyS.copyWith(color: AppColors.textSub),
        ),
        const SizedBox(height: 16),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            FilledButton.icon(
              key: const ValueKey('album-play-button'),
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.accent,
                foregroundColor: Colors.black,
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 12,
                ),
              ),
              onPressed: onPlayAlbum,
              icon: const Icon(Icons.play_arrow_rounded, size: 20),
              label: Text(
                context.tr('album.playAlbum'),
                style: AppText.bodyM.copyWith(
                  color: Colors.black,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            Text(
              context.tr('album.streamHint'),
              style: AppText.bodyXS.copyWith(color: AppColors.muted),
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
        20,
      ),
      child: desktop
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                cover,
                const SizedBox(width: 24),
                Expanded(child: info),
              ],
            )
          : Column(children: [cover, const SizedBox(height: 16), info]),
    );
  }
}

class _AlbumTrackRow extends StatefulWidget {
  const _AlbumTrackRow({
    super.key,
    required this.item,
    required this.albumArtist,
    required this.isSeed,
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
  final String albumArtist;
  final bool isSeed;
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
  State<_AlbumTrackRow> createState() => _AlbumTrackRowState();
}

class _AlbumTrackRowState extends State<_AlbumTrackRow> {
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
    final durationLabel = dur > Duration.zero
        ? '${dur.inMinutes}:${(dur.inSeconds % 60).toString().padLeft(2, '0')}'
        : '—';
    final showArtistSub =
        item.artist.isNotEmpty &&
        item.artist.toLowerCase() != widget.albumArtist.toLowerCase();

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) {
        setState(() => _hovered = true);
        _warmTimer?.cancel();
        _warmTimer = Timer(const Duration(milliseconds: 150), () {
          if (mounted) context.read<AlbumCubit>().warmTrack(item);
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
                width: 32,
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
                          '${item.trackNumber}',
                          style: AppText.bodyS.copyWith(color: AppColors.muted),
                        ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppText.bodyM.copyWith(
                        color: widget.isCurrent
                            ? AppColors.accent
                            : AppColors.text,
                        fontWeight: widget.isCurrent || widget.isSeed
                            ? FontWeight.w600
                            : FontWeight.w400,
                      ),
                    ),
                    if (showArtistSub)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          item.artist,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppText.bodyXS.copyWith(
                            color: AppColors.textSub,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              if (widget.canAddActions || widget.inLibrary) ...[
                IconButton(
                  key: ValueKey('album-add-${item.id}'),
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
                      key: ValueKey('album-more-${item.id}'),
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
                  durationLabel,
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
