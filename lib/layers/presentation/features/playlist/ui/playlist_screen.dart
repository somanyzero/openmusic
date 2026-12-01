import 'dart:async';

import 'package:owlsonic/layers/presentation/features/playlist/ui/mixed_playlist_list.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/services/cloud/auto_sync_service.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/core/layout/app_layout.dart';
import 'package:owlsonic/core/layout/adaptive_presentation.dart';
import 'package:owlsonic/layers/domain/entities/playlist.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/features/playlist/bloc/playlist_detail/playlist_detail_bloc.dart';
import 'package:owlsonic/layers/presentation/shared/models/ui_error_localization.dart';
import 'package:owlsonic/layers/presentation/features/track/bloc/track/track_bloc.dart';
import 'package:owlsonic/layers/presentation/features/playlist/ui/widgets/playlist_cover.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/cached_image.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/snackbars/custom_snack_bar.dart';
import 'package:owlsonic/layers/presentation/features/track/ui/widgets/track_item.dart';
import 'package:owlsonic/layers/presentation/features/library/ui/library_screen.dart';
import 'package:owlsonic/layers/presentation/features/playlist/ui/widgets/playlist_components.dart';
import 'package:owlsonic/layers/presentation/features/album/ui/album_screen.dart';
import 'package:owlsonic/layers/presentation/features/artist_catalog/ui/artist_catalog_screen.dart';
import 'package:owlsonic/layers/presentation/features/playlist/ui/playlist_smart_cleanup_screen.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/stagger_item.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/desktop_state_view.dart';

class PlaylistScreen extends StatelessWidget {
  const PlaylistScreen({super.key});

  @override
  Widget build(BuildContext context) => const _PlaylistScreenBody();
}

class _PlaylistScreenBody extends StatefulWidget {
  const _PlaylistScreenBody();

  @override
  State<_PlaylistScreenBody> createState() => _PlaylistScreenBodyState();
}

class _PlaylistScreenBodyState extends State<_PlaylistScreenBody> {
  bool _isEditing = false;
  bool _addingTracksInline = false;
  bool _renamingInline = false;
  String? _selectedTrackId;

  void _openSmartCleanup(BuildContext ctx, String playlistId) {
    Navigator.of(ctx).push(
      MaterialPageRoute<void>(
        builder: (_) => PlaylistSmartCleanupScreen(playlistId: playlistId),
      ),
    );
  }

  void _showMoreMenu(BuildContext ctx) {
    final loaded = ctx.read<PlaylistDetailBloc>().state;
    final playlistId = loaded is PlaylistDetailLoaded
        ? loaded.playlist.id
        : null;
    if (AppLayout.isDesktopPlatform) {
      final size = MediaQuery.sizeOf(ctx);
      showMenu<String>(
        context: ctx,
        position: RelativeRect.fromLTRB(size.width - 210, 52, 20, 0),
        items: [
          if (playlistId != null)
            PopupMenuItem(
              value: 'smart_cleanup',
              child: Text(ctx.tr('smartCleanup.menuAction')),
            ),
          PopupMenuItem(value: 'rename', child: Text(ctx.tr('playlist.edit'))),
          PopupMenuItem(
            value: 'delete',
            child: Text(ctx.tr('playlist.delete')),
          ),
        ],
      ).then((action) {
        if (!mounted || !ctx.mounted) return;
        if (action == 'smart_cleanup' && playlistId != null) {
          _openSmartCleanup(ctx, playlistId);
        }
        if (action == 'rename') _showRenameSheet(ctx);
        if (action == 'delete') _confirmDelete(ctx);
      });
      return;
    }
    showModalBottomSheet(
      context: ctx,
      backgroundColor: Colors.transparent,
      useRootNavigator: true,
      builder: (sheetCtx) => PlaylistActionsSheet(
        onRename: () {
          Navigator.of(sheetCtx).pop();
          if (ctx.mounted) _showRenameSheet(ctx);
        },
        onDelete: () {
          Navigator.of(sheetCtx).pop();
          if (ctx.mounted) _confirmDelete(ctx);
        },
      ),
    );
  }

  void _showRenameSheet(BuildContext ctx) {
    final bloc = ctx.read<PlaylistDetailBloc>();
    final loaded = bloc.state;
    if (loaded is! PlaylistDetailLoaded) return;
    if (AppLayout.isDesktopPlatform) {
      setState(() {
        _isEditing = false;
        _renamingInline = true;
      });
      return;
    }
    AdaptivePresentation.showSurface<void>(
      ctx,
      maxWidth: 480,
      maxHeight: 600,
      builder: (sheetCtx) => PlaylistRenameSheet(
        initialName: loaded.playlist.name,
        initialDescription: loaded.playlist.description,
        initialImageUrl: loaded.playlist.imageUrl,
        onSave: (name, description, imageUrl) {
          bloc.add(
            PlaylistDetailRename(
              name: name,
              description: description,
              imageUrl: imageUrl,
            ),
          );
          Navigator.of(sheetCtx).pop();
        },
      ),
    );
  }

  void _confirmDelete(BuildContext ctx) {
    final bloc = ctx.read<PlaylistDetailBloc>();
    showDialog(
      context: ctx,
      builder: (dialogCtx) => AlertDialog(
        backgroundColor: AppColors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.l),
        ),
        title: Text(context.tr('playlist.delete'), style: AppText.display3),
        content: Text(
          context.tr('playlist.deleteConfirm'),
          style: AppText.bodyM,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(),
            child: Text(
              context.tr('common.cancel'),
              style: AppText.bodyL.copyWith(color: AppColors.textSub),
            ),
          ),
          TextButton(
            onPressed: () {
              bloc.add(const PlaylistDetailDelete());
              Navigator.of(dialogCtx).pop();
            },
            child: Text(
              context.tr('common.delete'),
              style: AppText.bodyL.copyWith(color: AppColors.error),
            ),
          ),
        ],
      ),
    );
  }

  void _syncTrack(BuildContext ctx, Track track) {
    unawaited(getIt<AutoSyncService>().syncTrack(track.id));
    CustomSnackBar.info(ctx, ctx.tr('playlist.syncingTrack'));
  }

  void _showTrackOptions(BuildContext ctx, Track track) {
    final bloc = ctx.read<PlaylistDetailBloc>();
    final detail = bloc.state;
    final unsynced =
        detail is PlaylistDetailLoaded &&
        detail.playlist.unsyncedTrackIds.contains(track.id) &&
        getIt.isRegistered<AutoSyncService>();
    if (AppLayout.isDesktopPlatform) {
      final box = ctx.findRenderObject() as RenderBox?;
      final offset = box?.localToGlobal(Offset.zero) ?? Offset.zero;
      showMenu<String>(
        context: ctx,
        position: RelativeRect.fromLTRB(offset.dx + 16, offset.dy + 20, 0, 0),
        items: [
          PopupMenuItem(
            value: 'artist',
            child: Text(ctx.tr('artistCatalog.goToArtist')),
          ),
          PopupMenuItem(value: 'album', child: Text(ctx.tr('album.goToAlbum'))),
          if (unsynced)
            PopupMenuItem(
              value: 'sync',
              child: Text(ctx.tr('playlist.syncTrack')),
            ),
          PopupMenuItem(
            value: 'remove',
            child: Text(ctx.tr('playlist.removeTrack')),
          ),
        ],
      ).then((action) {
        if (action == 'artist' && ctx.mounted) openArtistForTrack(ctx, track);
        if (action == 'album' && ctx.mounted) openAlbumForTrack(ctx, track);
        if (action == 'remove') bloc.add(PlaylistDetailRemoveTrack(track.id));
        if (action == 'sync' && ctx.mounted) _syncTrack(ctx, track);
      });
      return;
    }
    showModalBottomSheet(
      context: ctx,
      backgroundColor: Colors.transparent,
      useRootNavigator: true,
      builder: (sheetCtx) => PlaylistTrackOptionsSheet(
        track: track,
        onGoToArtist: () {
          Navigator.of(sheetCtx).pop();
          if (ctx.mounted) openArtistForTrack(ctx, track);
        },
        onGoToAlbum: () {
          Navigator.of(sheetCtx).pop();
          if (ctx.mounted) openAlbumForTrack(ctx, track);
        },
        onRemove: () {
          bloc.add(PlaylistDetailRemoveTrack(track.id));
          Navigator.of(sheetCtx).pop();
        },
        onSync: unsynced
            ? () {
                Navigator.of(sheetCtx).pop();
                if (ctx.mounted) _syncTrack(ctx, track);
              }
            : null,
      ),
    );
  }

  void _showAddTrackSheet(BuildContext ctx) {
    if (AppLayout.isDesktopPlatform) {
      setState(() {
        _isEditing = false;
        _addingTracksInline = !_addingTracksInline;
      });
      return;
    }
    final detailBloc = ctx.read<PlaylistDetailBloc>();
    final trackState = ctx.read<TrackBloc>().state;
    final allTracks = trackState is TrackLoaded
        ? trackState.tracks
        : const <Track>[];
    AdaptivePresentation.showSurface<void>(
      ctx,
      maxWidth: 560,
      maxHeight: 660,
      builder: (_) => BlocProvider.value(
        value: detailBloc,
        child: PlaylistAddTracksSheet(
          allTracks: allTracks,
          onAdd: (track) {
            detailBloc.add(PlaylistDetailAddTrack(track));
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return BlocListener<PlaylistDetailBloc, PlaylistDetailState>(
      listener: (context, state) {
        if (state is PlaylistDetailDeleted) {
          AdaptivePresentation.close(context);
        }
        if (state is PlaylistDetailLoaded && state.error != null) {
          CustomSnackBar.uiError(context, state.error!);
        }
      },
      child: BlocBuilder<PlaylistDetailBloc, PlaylistDetailState>(
        builder: (context, state) {
          return Scaffold(
            backgroundColor: AppColors.bg,
            appBar: _buildAppBar(context, state),
            body: switch (state) {
              PlaylistDetailLoading() || PlaylistDetailInitial() =>
                AppLayout.isDesktopPlatform
                    ? DesktopStateView(
                        icon: Icons.queue_music,
                        title: context.tr('common.loading'),
                        loading: true,
                      )
                    : const Center(
                        child: CircularProgressIndicator(
                          color: AppColors.accent,
                          strokeWidth: 1.5,
                        ),
                      ),
              PlaylistDetailError(:final error) => Center(
                child: Padding(
                  padding: const EdgeInsets.all(32),
                  child: Text(
                    error.localized(context),
                    style: AppText.bodyL.copyWith(color: AppColors.textSub),
                    textAlign: TextAlign.center,
                  ),
                ),
              ),
              PlaylistDetailLoaded(:final playlist, :final tracks) =>
                MixedPlaylistGate(
                  playlistId: playlist.id,
                  onAddTrack: () => _showAddTrackSheet(context),
                  fallback: _isEditing
                      ? _buildEditView(context, playlist, tracks)
                      : _buildViewMode(context, playlist, tracks),
                ),
              PlaylistDetailDeleted() => const SizedBox.shrink(),
            },
          );
        },
      ),
    );
  }

  AppBar _buildAppBar(BuildContext context, PlaylistDetailState state) {
    final playlistName = state is PlaylistDetailLoaded
        ? state.playlist.name
        : '';
    final desktop = AppLayout.isDesktopPlatform;

    return AppBar(
      backgroundColor: AppColors.bg,
      scrolledUnderElevation: 0,
      automaticallyImplyLeading: !desktop || Navigator.of(context).canPop(),
      title: desktop && !_isEditing
          ? null
          : Text(
              _isEditing ? context.tr('common.edit') : playlistName,
              style: desktop ? AppText.display2 : AppText.display3,
            ),
      actions: _isEditing
          ? [
              TextButton(
                onPressed: () => setState(() => _isEditing = false),
                child: Text(
                  context.tr('common.done'),
                  style: AppText.bodyL.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
            ]
          : [
              if (state is PlaylistDetailLoaded) ...[
                IconButton(
                  key: const ValueKey('playlist-smart-cleanup-button'),
                  tooltip: context.tr('smartCleanup.menuAction'),
                  icon: const Icon(
                    Icons.auto_fix_high_rounded,
                    color: AppColors.textSub,
                    size: 20,
                  ),
                  onPressed: () =>
                      _openSmartCleanup(context, state.playlist.id),
                ),
                IconButton(
                  tooltip: context.tr('common.edit'),
                  icon: const Icon(
                    Icons.swap_vert_rounded,
                    color: AppColors.textSub,
                    size: 20,
                  ),
                  onPressed: () => setState(() => _isEditing = true),
                ),
                IconButton(
                  icon: const Icon(
                    Icons.more_vert,
                    color: AppColors.textSub,
                    size: 22,
                  ),
                  onPressed: () => _showMoreMenu(context),
                ),
              ],
            ],
    );
  }

  Widget _buildViewMode(
    BuildContext context,
    Playlist playlist,
    List<Track> tracks,
  ) {
    final desktop = AppLayout.isDesktopPlatform;
    return BlocSelector<
      PlayerBloc,
      PlayerState,
      ({String? currentTrackId, bool isPlaying})
    >(
      selector: (s) =>
          (currentTrackId: s.currentTrack?.id, isPlaying: s.isPlaying),
      builder: (context, playerSel) {
        final isPlayingThis =
            playerSel.currentTrackId != null &&
            tracks.any((track) => track.id == playerSel.currentTrackId);

        if (desktop) {
          final pad = AppLayout.desktopPaddingFor(
            MediaQuery.sizeOf(context).width,
          );
          final showInlineAdd = tracks.isEmpty || _addingTracksInline;
          return Column(
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(pad, 16, pad, 20),
                child: Row(
                  crossAxisAlignment: _renamingInline
                      ? CrossAxisAlignment.start
                      : CrossAxisAlignment.end,
                  children: [
                    PlaylistCover(
                      imageUrl: playlist.imageUrl,
                      generatedImageUrls: tracks
                          .map((track) => track.imageUrl)
                          .whereType<String>()
                          .take(4)
                          .toList(),
                      width: 132,
                      height: 132,
                      borderRadius: BorderRadius.circular(AppRadius.m),
                    ),
                    const SizedBox(width: 24),
                    Expanded(
                      child: _renamingInline
                          ? _DesktopInlinePlaylistEditor(
                              initialName: playlist.name,
                              initialDescription: playlist.description,
                              initialImageUrl: playlist.imageUrl,
                              onCancel: () =>
                                  setState(() => _renamingInline = false),
                              onSave: (name, description, imageUrl) {
                                context.read<PlaylistDetailBloc>().add(
                                  PlaylistDetailRename(
                                    name: name,
                                    description: description,
                                    imageUrl: imageUrl,
                                  ),
                                );
                                setState(() => _renamingInline = false);
                              },
                            )
                          : Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                InkWell(
                                  key: const ValueKey('playlist-header-title'),
                                  borderRadius: BorderRadius.circular(6),
                                  onTap: () =>
                                      setState(() => _renamingInline = true),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 2,
                                    ),
                                    child: Text(
                                      playlist.name,
                                      style: AppText.display2,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ),
                                if (playlist.description?.trim().isNotEmpty ==
                                    true)
                                  Text(
                                    playlist.description!,
                                    style: AppText.bodyM,
                                    maxLines: 3,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                const SizedBox(height: 8),
                                Text(
                                  context.tr(
                                    'common.trackCount',
                                    namedArgs: {'count': '${tracks.length}'},
                                  ),
                                  style: AppText.bodyXS,
                                ),
                                const SizedBox(height: 12),
                                Wrap(
                                  spacing: 10,
                                  runSpacing: 8,
                                  children: [
                                    FilledButton.icon(
                                      onPressed: tracks.isEmpty
                                          ? null
                                          : () {
                                              if (isPlayingThis) {
                                                context.read<PlayerBloc>().add(
                                                  PlayerPlayPauseToggled(),
                                                );
                                              } else {
                                                context.read<PlayerBloc>().add(
                                                  PlayerQueueSet(tracks),
                                                );
                                              }
                                            },
                                      icon: Icon(
                                        isPlayingThis && playerSel.isPlaying
                                            ? Icons.pause
                                            : Icons.play_arrow,
                                        size: 18,
                                      ),
                                      label: Text(
                                        context.tr(
                                          isPlayingThis && playerSel.isPlaying
                                              ? 'playlist.pause'
                                              : 'playlist.playAll',
                                        ),
                                      ),
                                    ),
                                    OutlinedButton.icon(
                                      key: const ValueKey(
                                        'playlist-desktop-add-tracks-toggle',
                                      ),
                                      onPressed: () => setState(
                                        () => _addingTracksInline =
                                            !_addingTracksInline,
                                      ),
                                      icon: Icon(
                                        showInlineAdd && tracks.isNotEmpty
                                            ? Icons.check_rounded
                                            : Icons.add_rounded,
                                        size: 18,
                                      ),
                                      label: Text(
                                        context.tr(
                                          showInlineAdd && tracks.isNotEmpty
                                              ? 'common.done'
                                              : 'playlist.addTrack',
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                    ),
                  ],
                ),
              ),
              if (tracks.isNotEmpty)
                Expanded(
                  key: const ValueKey('playlist-tracks-expanded'),
                  flex: showInlineAdd ? 5 : 1,
                  child: DesktopLibraryTrackTable(
                    tracks: tracks,
                    onMore: _showTrackOptions,
                    unsyncedTrackIds: playlist.unsyncedTrackIds,
                  ),
                ),
              if (showInlineAdd)
                Expanded(
                  key: const ValueKey('playlist-inline-add-expanded'),
                  flex: tracks.isEmpty ? 1 : 4,
                  child: _DesktopInlineAddTracksSection(
                    playlistTrackIds: playlist.trackIds.toSet(),
                    horizontalPadding: pad,
                    showClose: tracks.isNotEmpty,
                    onClose: () => setState(() => _addingTracksInline = false),
                    onAdd: (track) {
                      if (!_addingTracksInline) {
                        setState(() => _addingTracksInline = true);
                      }
                      context.read<PlaylistDetailBloc>().add(
                        PlaylistDetailAddTrack(track),
                      );
                    },
                  ),
                ),
            ],
          );
        }

        return CustomScrollView(
          slivers: [
            SliverToBoxAdapter(child: _buildHeader(playlist, tracks)),
            if (tracks.isNotEmpty)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
                  child: PlaylistPlayButton(
                    isPlayingThis: isPlayingThis && playerSel.isPlaying,
                    onTap: () {
                      if (isPlayingThis) {
                        context.read<PlayerBloc>().add(
                          PlayerPlayPauseToggled(),
                        );
                      } else {
                        context.read<PlayerBloc>().add(PlayerQueueSet(tracks));
                      }
                    },
                  ),
                ),
              ),
            if (tracks.isEmpty)
              SliverFillRemaining(
                child: Center(
                  child: Text(
                    context.tr('playlist.empty'),
                    style: AppText.bodyM,
                  ),
                ),
              )
            else ...[
              if (desktop)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(24, 8, 24, 12),
                    child: Row(
                      children: [
                        Expanded(
                          flex: 5,
                          child: Text(
                            context.tr('library.tracks').toUpperCase(),
                            style: AppText.label,
                          ),
                        ),
                        Expanded(
                          flex: 2,
                          child: Text(
                            context.tr('track.album').toUpperCase(),
                            style: AppText.label,
                          ),
                        ),
                        SizedBox(
                          width: 80,
                          child: Text(
                            context.tr('track.duration').toUpperCase(),
                            style: AppText.label,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              SliverList.builder(
                itemCount: tracks.length,
                itemBuilder: (context, index) {
                  final track = tracks[index];
                  final minutes = track.duration.inMinutes;
                  final duration =
                      '$minutes:${(track.duration.inSeconds % 60).toString().padLeft(2, '0')}';
                  return StaggerItem(
                    index: index,
                    child: GestureDetector(
                      onLongPress: () => _showTrackOptions(context, track),
                      onSecondaryTap: desktop
                          ? () => _showTrackOptions(context, track)
                          : null,
                      onDoubleTap: desktop
                          ? () => context.read<PlayerBloc>().add(
                              PlayerQueueSet(tracks, startTrack: track),
                            )
                          : null,
                      child: Row(
                        children: [
                          Expanded(
                            flex: 5,
                            child: Container(
                              color: desktop && _selectedTrackId == track.id
                                  ? AppColors.surface2
                                  : Colors.transparent,
                              child: TrackItem(
                                track: track,
                                isPlaying: playerSel.isPlaying,
                                isCurrent: track.id == playerSel.currentTrackId,
                                isAvailable: track.isReadyToPlay,
                                onTap: () {
                                  if (desktop) {
                                    setState(() => _selectedTrackId = track.id);
                                    return;
                                  }
                                  context.read<PlayerBloc>().add(
                                    PlayerQueueSet(tracks, startTrack: track),
                                  );
                                },
                                onMoreTap: desktop
                                    ? () => _showTrackOptions(context, track)
                                    : null,
                              ),
                            ),
                          ),
                          if (playlist.unsyncedTrackIds.contains(track.id))
                            Padding(
                              padding: const EdgeInsets.only(right: 16),
                              child: Tooltip(
                                message: context.tr('playlist.notSynced'),
                                child: const Icon(
                                  Icons.cloud_off_outlined,
                                  size: 18,
                                  color: AppColors.muted,
                                ),
                              ),
                            ),
                          if (desktop) ...[
                            Expanded(
                              flex: 2,
                              child: Text(
                                track.album ?? '—',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: AppText.bodyS,
                              ),
                            ),
                            SizedBox(
                              width: 80,
                              child: Text(duration, style: AppText.bodyS),
                            ),
                          ],
                        ],
                      ),
                    ),
                  );
                },
              ),
            ],
            const SliverToBoxAdapter(child: SizedBox(height: 24)),
          ],
        );
      },
    );
  }

  Widget _buildEditView(
    BuildContext context,
    Playlist playlist,
    List<Track> tracks,
  ) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 8, 24, 12),
          child: Row(
            children: [
              Text(
                context.tr(
                  'common.trackCount',
                  namedArgs: {'count': tracks.length.toString()},
                ),
                style: AppText.label,
              ),
              const Spacer(),
              TextButton.icon(
                onPressed: () => _showAddTrackSheet(context),
                icon: const Icon(Icons.add, size: 16),
                label: Text(context.tr('playlist.addTrack')),
              ),
              Text(
                context.tr('playlist.holdToDrag').toUpperCase(),
                style: AppText.label,
              ),
            ],
          ),
        ),
        Expanded(
          child: Builder(
            builder: (context) {
              final seen = <String, int>{};
              final keys = <String>[
                for (final track in tracks)
                  '${track.id}#${seen[track.id] = (seen[track.id] ?? 0) + 1}',
              ];
              return ReorderableListView.builder(
                itemCount: tracks.length,
                onReorderItem: (oldIndex, newIndex) {
                  context.read<PlaylistDetailBloc>().add(
                    PlaylistDetailReorder(oldIndex, newIndex),
                  );
                },
                proxyDecorator: (child, index, animation) =>
                    Material(color: Colors.transparent, child: child),
                itemBuilder: (context, index) {
                  final track = tracks[index];
                  return PlaylistEditableTrackItem(
                    key: ValueKey(keys[index]),
                    track: track,
                    onRemove: () => context.read<PlaylistDetailBloc>().add(
                      PlaylistDetailRemoveTrack(track.id, index: index),
                    ),
                  );
                },
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildHeader(Playlist playlist, List<Track> tracks) {
    final generatedImageUrls = tracks
        .map((track) => track.imageUrl?.trim())
        .whereType<String>()
        .where((url) => url.isNotEmpty)
        .take(4)
        .toList(growable: false);
    final hasCover =
        (playlist.imageUrl?.trim().isNotEmpty ?? false) ||
        generatedImageUrls.isNotEmpty;

    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 12, 24, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (hasCover) ...[
            PlaylistCover(
              imageUrl: playlist.imageUrl,
              generatedImageUrls: generatedImageUrls,
              width: 120,
              height: 120,
              borderRadius: BorderRadius.circular(AppRadius.m),
            ),
            const SizedBox(height: 16),
          ],
          Text(playlist.name, style: AppText.display2),
          if (playlist.description?.trim().isNotEmpty ?? false) ...[
            const SizedBox(height: 6),
            Text(playlist.description!, style: AppText.bodyM),
          ],
          const SizedBox(height: 6),
          Text(
            'common.trackCount'.tr(
              namedArgs: {'count': tracks.length.toString()},
            ),
            style: AppText.bodyXS,
          ),
        ],
      ),
    );
  }
}

class _DesktopInlinePlaylistEditor extends StatefulWidget {
  const _DesktopInlinePlaylistEditor({
    required this.initialName,
    required this.initialDescription,
    required this.initialImageUrl,
    required this.onSave,
    required this.onCancel,
  });

  final String initialName;
  final String? initialDescription;
  final String? initialImageUrl;
  final void Function(String name, String? description, String? imageUrl)
  onSave;
  final VoidCallback onCancel;

  @override
  State<_DesktopInlinePlaylistEditor> createState() =>
      _DesktopInlinePlaylistEditorState();
}

class _DesktopInlinePlaylistEditorState
    extends State<_DesktopInlinePlaylistEditor> {
  late final TextEditingController _nameCtrl = TextEditingController(
    text: widget.initialName,
  );
  late final TextEditingController _descCtrl = TextEditingController(
    text: widget.initialDescription ?? '',
  );
  late final TextEditingController _imageCtrl = TextEditingController(
    text: widget.initialImageUrl ?? '',
  );
  late bool _canSave = widget.initialName.trim().isNotEmpty;

  @override
  void dispose() {
    _nameCtrl.dispose();
    _descCtrl.dispose();
    _imageCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    if (!_canSave) return;
    final desc = _descCtrl.text.trim();
    final image = _imageCtrl.text.trim();
    widget.onSave(
      _nameCtrl.text.trim(),
      desc.isEmpty ? null : desc,
      image.isEmpty ? null : image,
    );
  }

  InputDecoration _fieldDecoration(String hint) => InputDecoration(
    isDense: true,
    hintText: hint,
    hintStyle: AppText.bodyM.copyWith(color: AppColors.muted),
    filled: true,
    fillColor: AppColors.surface,
    contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(10),
      borderSide: const BorderSide(color: AppColors.border),
    ),
    enabledBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(10),
      borderSide: const BorderSide(color: AppColors.border),
    ),
    focusedBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(10),
      borderSide: const BorderSide(color: AppColors.borderAct),
    ),
  );

  @override
  Widget build(BuildContext context) {
    return Focus(
      onKeyEvent: (node, event) {
        if (event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.escape) {
          widget.onCancel();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              key: const ValueKey('playlist-inline-name-input'),
              controller: _nameCtrl,
              autofocus: true,
              maxLength: 50,
              style: AppText.bodyL.copyWith(fontWeight: FontWeight.w600),
              onChanged: (v) => setState(() => _canSave = v.trim().isNotEmpty),
              onSubmitted: (_) => _submit(),
              decoration: _fieldDecoration(
                context.tr('playlist.nameHint'),
              ).copyWith(counterText: ''),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _descCtrl,
              maxLines: 2,
              style: AppText.bodyS,
              decoration: _fieldDecoration(
                context.tr('playlist.descriptionHint'),
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _imageCtrl,
              maxLines: 1,
              style: AppText.bodyS,
              onSubmitted: (_) => _submit(),
              decoration: _fieldDecoration(context.tr('playlist.imageUrlHint')),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                FilledButton(
                  onPressed: _canSave ? _submit : null,
                  child: Text(context.tr('common.save')),
                ),
                const SizedBox(width: 8),
                TextButton(
                  onPressed: widget.onCancel,
                  child: Text(context.tr('common.cancel')),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _DesktopInlineAddTracksSection extends StatefulWidget {
  const _DesktopInlineAddTracksSection({
    required this.playlistTrackIds,
    required this.horizontalPadding,
    required this.showClose,
    required this.onClose,
    required this.onAdd,
  });

  final Set<String> playlistTrackIds;
  final double horizontalPadding;
  final bool showClose;
  final VoidCallback onClose;
  final ValueChanged<Track> onAdd;

  @override
  State<_DesktopInlineAddTracksSection> createState() =>
      _DesktopInlineAddTracksSectionState();
}

class _DesktopInlineAddTracksSectionState
    extends State<_DesktopInlineAddTracksSection> {
  final _filterController = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _filterController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final allTracks = context.select<TrackBloc, List<Track>>(
      (bloc) => bloc.state is TrackLoaded
          ? (bloc.state as TrackLoaded).tracks
          : const <Track>[],
    );
    final q = _query.trim().toLowerCase();
    final available = allTracks
        .where((track) {
          if (widget.playlistTrackIds.contains(track.id)) return false;
          if (q.isEmpty) return true;
          if (track.title.toLowerCase().contains(q)) return true;
          return track.artists.any((a) => a.name.toLowerCase().contains(q));
        })
        .toList(growable: false);

    return Container(
      key: const ValueKey('playlist-inline-add-section'),
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: AppColors.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(
              widget.horizontalPadding,
              14,
              widget.horizontalPadding,
              10,
            ),
            child: Row(
              children: [
                Text(context.tr('playlist.addTrack'), style: AppText.display3),
                const SizedBox(width: 16),
                Expanded(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 340),
                    child: SizedBox(
                      height: 36,
                      child: TextField(
                        key: const ValueKey('playlist-inline-filter-input'),
                        controller: _filterController,
                        onChanged: (v) => setState(() => _query = v),
                        style: AppText.bodyS,
                        decoration: InputDecoration(
                          isDense: true,
                          hintText: context.tr('common.search'),
                          hintStyle: AppText.bodyS.copyWith(
                            color: AppColors.muted,
                          ),
                          prefixIcon: const Icon(
                            Icons.search_rounded,
                            size: 17,
                            color: AppColors.textSub,
                          ),
                          suffixIcon: _query.isNotEmpty
                              ? IconButton(
                                  icon: const Icon(
                                    Icons.close_rounded,
                                    size: 15,
                                    color: AppColors.muted,
                                  ),
                                  onPressed: () {
                                    _filterController.clear();
                                    setState(() => _query = '');
                                  },
                                )
                              : null,
                          filled: true,
                          fillColor: AppColors.surface,
                          contentPadding: const EdgeInsets.symmetric(
                            vertical: 8,
                          ),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: const BorderSide(
                              color: AppColors.border,
                            ),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: const BorderSide(
                              color: AppColors.border,
                            ),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: const BorderSide(
                              color: AppColors.borderAct,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                const Spacer(),
                if (widget.showClose)
                  IconButton(
                    tooltip: context.tr('common.close'),
                    onPressed: widget.onClose,
                    icon: const Icon(
                      Icons.close_rounded,
                      size: 18,
                      color: AppColors.muted,
                    ),
                  ),
              ],
            ),
          ),
          Expanded(
            child: available.isEmpty
                ? Center(
                    child: Text(
                      context.tr('playlist.noTracksToAdd'),
                      style: AppText.bodyM,
                    ),
                  )
                : ListView.builder(
                    padding: EdgeInsets.fromLTRB(
                      widget.horizontalPadding,
                      0,
                      widget.horizontalPadding,
                      20,
                    ),
                    itemCount: available.length,
                    itemBuilder: (context, index) {
                      final track = available[index];
                      final artists = track.artists
                          .map((a) => a.name)
                          .join(', ');
                      return Material(
                        color: Colors.transparent,
                        child: InkWell(
                          borderRadius: BorderRadius.circular(10),
                          onTap: () => widget.onAdd(track),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 6,
                            ),
                            child: Row(
                              children: [
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(
                                    AppRadius.xs,
                                  ),
                                  child: SizedBox(
                                    width: 38,
                                    height: 38,
                                    child: CachedImage(
                                      url: track.imageUrl,
                                      size: 38,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        track.title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: AppText.bodyL,
                                      ),
                                      if (artists.isNotEmpty)
                                        Text(
                                          artists,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: AppText.bodyM,
                                        ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 12),
                                OutlinedButton.icon(
                                  key: ValueKey(
                                    'playlist-inline-add-${track.id}',
                                  ),
                                  onPressed: () => widget.onAdd(track),
                                  style: OutlinedButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                      vertical: 6,
                                    ),
                                  ),
                                  icon: const Icon(Icons.add_rounded, size: 16),
                                  label: Text(context.tr('common.add')),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
