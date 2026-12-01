import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:owlsonic/core/app_router/app_router_names.dart';
import 'package:owlsonic/core/layout/app_layout.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/layers/domain/entities/playlist.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/presentation/features/cloud_status/cloud_status_cubit.dart';
import 'package:owlsonic/layers/presentation/features/history/bloc/history/history_bloc.dart';
import 'package:owlsonic/layers/presentation/features/home/ui/new_releases_shelf.dart';
import 'package:owlsonic/layers/presentation/features/home/ui/shared_home_sections.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/features/player/ui/widgets/wave_card.dart';
import 'package:owlsonic/layers/presentation/features/playlist/bloc/playlist/playlist_bloc.dart';
import 'package:owlsonic/layers/presentation/features/playlist/ui/widgets/playlist_cover.dart';
import 'package:owlsonic/layers/presentation/features/playlist/ui/widgets/sheets/create_playlist_sheet.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/app_surface.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/cached_image.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/owlsonic_glyph.dart';

/// Desktop Home: Wave + Mood Map stay the primary entry points, followed by
/// a compact quick-resume grid, discovery server shelves (deduplicated against
/// local shelves), and tactile artwork shelves with hover play actions.
class DesktopHome extends StatelessWidget {
  const DesktopHome({super.key, required this.tracks});

  final List<Track> tracks;

  static const _dedupedServerSections = {
    HomeSectionId.continueListening,
    HomeSectionId.recentLibrary,
  };

  @override
  Widget build(BuildContext context) {
    final windowWidth = MediaQuery.sizeOf(context).width;
    final pad = AppLayout.desktopPaddingFor(windowWidth);
    return Scaffold(
      backgroundColor: AppColors.bg,
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              maxWidth: AppLayout.desktopRailWidth,
            ),
            child: ListView(
              padding: EdgeInsets.fromLTRB(pad, 22, pad, 44),
              children: [
                const _DesktopHomeHeader(),
                const SizedBox(height: 18),
                if (tracks.isEmpty)
                  const _EmptyLibraryHome()
                else ...[
                  const _PrimaryFeatures(),
                  const _QuickResumeGrid(),
                ],
                const NewReleasesShelf(desktop: true),
                if (tracks.isNotEmpty) ...[
                  _RecentlyAddedShelf(tracks: tracks),
                  const _PlaylistsShelf(),
                ],
                // Server discovery sections aligned flush with the desktop grid.
                // When the user has a local library, skip server continue/recent
                // duplicates so the same tracks aren't shown twice.
                SharedHomeSections(
                  horizontalPadding: 0,
                  excludeSections: tracks.isNotEmpty
                      ? _dedupedServerSections
                      : const {},
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DesktopHomeHeader extends StatelessWidget {
  const _DesktopHomeHeader();

  static const _weekdayKeys = [
    'time.monday',
    'time.tuesday',
    'time.wednesday',
    'time.thursday',
    'time.friday',
    'time.saturday',
    'time.sunday',
  ];

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final greetingKey = switch (now.hour) {
      >= 5 && < 12 => 'time.goodMorning',
      >= 12 && < 17 => 'time.goodAfternoon',
      >= 17 && < 22 => 'time.goodEvening',
      _ => 'time.goodNight',
    };
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                context.tr(greetingKey),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppText.display2,
              ),
              const SizedBox(height: 2),
              Text(
                context.tr(_weekdayKeys[now.weekday - 1]),
                style: AppText.bodyS.copyWith(color: AppColors.textSub),
              ),
            ],
          ),
        ),
        OutlinedButton.icon(
          key: const ValueKey('home-explore-music'),
          onPressed: () => context.pushNamed(AppRouterNames.catalog),
          icon: const Icon(Icons.public, size: 17),
          label: Text(context.tr('catalog.explore')),
        ),
      ],
    );
  }
}

/// Full-width Hero Wave banner as the primary focal point of Desktop Home.
class _PrimaryFeatures extends StatelessWidget {
  const _PrimaryFeatures();

  @override
  Widget build(BuildContext context) => const WaveCard(padding: EdgeInsets.zero);
}

/// Compact Spotify-style 3x2 quick-resume grid of the most recently played
/// tracks so the user can jump back into music with one click above the fold.
class _QuickResumeGrid extends StatelessWidget {
  const _QuickResumeGrid();

  @override
  Widget build(BuildContext context) => BlocBuilder<HistoryBloc, HistoryState>(
    builder: (context, state) {
      if (state is! HistoryLoaded || state.tracks.isEmpty) {
        return const SizedBox.shrink();
      }
      final unique = <Track>[];
      final seen = <String>{};
      for (final track in state.tracks) {
        if (seen.add(track.id)) {
          unique.add(track);
          if (unique.length == 6) break;
        }
      }
      if (unique.isEmpty) return const SizedBox.shrink();

      return Padding(
        key: const ValueKey('desktop-quick-resume'),
        padding: const EdgeInsets.only(top: 26),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AppSectionLabel(context.tr('home.quickResume')),
            const SizedBox(height: 10),
            LayoutBuilder(
              builder: (context, constraints) {
                final columns = constraints.maxWidth >= 820 ? 3 : 2;
                const gap = 12.0;
                final tileWidth =
                    (constraints.maxWidth - gap * (columns - 1)) / columns;
                return Wrap(
                  spacing: gap,
                  runSpacing: gap,
                  children: [
                    for (final track in unique)
                      SizedBox(
                        width: tileWidth,
                        child: _QuickResumeTile(
                          track: track,
                          onTap: track.isReadyToPlay
                              ? () => _play(context, unique, track)
                              : null,
                        ),
                      ),
                  ],
                );
              },
            ),
          ],
        ),
      );
    },
  );
}

class _QuickResumeTile extends StatefulWidget {
  const _QuickResumeTile({required this.track, required this.onTap});

  final Track track;
  final VoidCallback? onTap;

  @override
  State<_QuickResumeTile> createState() => _QuickResumeTileState();
}

class _QuickResumeTileState extends State<_QuickResumeTile> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          height: 58,
          decoration: BoxDecoration(
            color: _hovered && enabled ? AppColors.surface2 : AppColors.surface,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: _hovered && enabled
                  ? AppColors.borderAct
                  : AppColors.border,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: Row(
            children: [
              SizedBox(
                width: 58,
                height: 58,
                child: CachedImage(
                  url: widget.track.imageUrl,
                  size: 58,
                  fallback: Container(
                    color: AppColors.surface2,
                    child: const Icon(
                      Icons.music_note_rounded,
                      size: 22,
                      color: AppColors.muted,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.track.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppText.bodyL.copyWith(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      _artists(widget.track),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppText.bodyXS.copyWith(color: AppColors.textSub),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(right: 10, left: 6),
                child: AnimatedOpacity(
                  duration: const Duration(milliseconds: 140),
                  opacity: _hovered && enabled ? 1.0 : 0.0,
                  child: Container(
                    width: 30,
                    height: 30,
                    decoration: const BoxDecoration(
                      shape: BoxShape.circle,
                      color: AppColors.text,
                    ),
                    child: const Icon(
                      Icons.play_arrow_rounded,
                      size: 18,
                      color: AppColors.bg,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A titled row that shows as many cards as fit the width. No horizontal
/// scrolling, so it behaves cleanly with a mouse and fills wide windows.
class _Shelf extends StatelessWidget {
  const _Shelf({
    required this.title,
    required this.itemBuilder,
    required this.itemCount,
    this.onShowAll,
  });

  final String title;
  final int itemCount;
  final Widget Function(BuildContext context, int index) itemBuilder;
  final VoidCallback? onShowAll;
  static const double cardWidth = 152;
  static const double gap = 14;

  @override
  Widget build(BuildContext context) => Padding(
      padding: const EdgeInsets.only(top: 30),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: AppText.display3.copyWith(
                    fontSize: 19,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.2,
                  ),
                ),
              ),
              if (onShowAll != null)
                TextButton(
                  onPressed: onShowAll,
                  child: Text(
                    context.tr('home.viewAll'),
                    style: AppText.bodyXS.copyWith(color: AppColors.textSub),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 12),
        LayoutBuilder(
          builder: (context, constraints) {
            final columns = AppLayout.gridColumnCount(
              availableWidth: constraints.maxWidth,
              minItemWidth: cardWidth,
              spacing: gap,
              minColumns: 2,
              maxColumns: 8,
            );
            final width =
                (constraints.maxWidth - gap * (columns - 1)) / columns;
            final shown = itemCount < columns ? itemCount : columns;
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (var i = 0; i < shown; i++) ...[
                  if (i > 0) const SizedBox(width: gap),
                  SizedBox(width: width, child: itemBuilder(context, i)),
                ],
              ],
            );
          },
        ),
      ],
    ),
  );
}

class _ArtworkCard extends StatefulWidget {
  const _ArtworkCard({
    required this.cover,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.showPlayOverlay = true,
  });

  final Widget cover;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool showPlayOverlay;

  @override
  State<_ArtworkCard> createState() => _ArtworkCardState();
}

class _ArtworkCardState extends State<_ArtworkCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) => MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: _hovered
                ? AppColors.surface2.withValues(alpha: 0.72)
                : AppColors.surface.withValues(alpha: 0.45),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: _hovered
                  ? AppColors.borderAct
                  : AppColors.border.withValues(alpha: 0.55),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              AspectRatio(
                aspectRatio: 1,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: AppColors.surface2,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: widget.cover,
                      ),
                    ),
                    if (widget.showPlayOverlay)
                      Positioned(
                        right: 8,
                        bottom: 8,
                        child: AnimatedSlide(
                          duration: const Duration(milliseconds: 150),
                          offset: _hovered
                              ? Offset.zero
                              : const Offset(0, 0.25),
                          child: AnimatedOpacity(
                            duration: const Duration(milliseconds: 150),
                            opacity: _hovered ? 1.0 : 0.0,
                            child: Container(
                              width: 36,
                              height: 36,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: AppColors.text,
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.black.withValues(alpha: 0.45),
                                    blurRadius: 10,
                                    offset: const Offset(0, 4),
                                  ),
                                ],
                              ),
                              child: const Icon(
                                Icons.play_arrow_rounded,
                                size: 22,
                                color: AppColors.bg,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              Text(
                widget.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppText.bodyL.copyWith(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                widget.subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppText.bodyM.copyWith(
                  fontSize: 12,
                  color: AppColors.textSub,
                ),
              ),
            ],
          ),
        ),
      ),
    );
}

Widget _trackCover(Track track) => LayoutBuilder(
  builder: (context, c) => CachedImage(
    url: track.imageUrl,
    size: c.maxWidth,
    fallback: const Icon(
      Icons.music_note_rounded,
      size: 32,
      color: AppColors.muted,
    ),
  ),
);

String _artists(Track track) => track.artists.map((a) => a.name).join(', ');

void _play(BuildContext context, List<Track> queue, Track track) =>
    context.read<PlayerBloc>().add(PlayerQueueSet(queue, startTrack: track));

class _PlaylistsShelf extends StatelessWidget {
  const _PlaylistsShelf();

  @override
  Widget build(BuildContext context) =>
      BlocBuilder<PlaylistBloc, PlaylistState>(
        builder: (context, state) {
          if (state is! PlaylistLoaded || state.playlists.isEmpty) {
            return const SizedBox.shrink();
          }
          final playlists = state.playlists;
          return _Shelf(
            title: context.tr('home.yourPlaylists'),
            // One extra slot for the "+ New playlist" tile.
            itemCount: playlists.length + 1,
            onShowAll: () => context.goNamed(AppRouterNames.allPlaylists),
            itemBuilder: (context, i) => i == playlists.length
                ? const _NewPlaylistTile()
                : _PlaylistCard(playlist: playlists[i]),
          );
        },
      );
}

class _PlaylistCard extends StatelessWidget {
  const _PlaylistCard({required this.playlist});

  final PlaylistSummary playlist;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      // Stacked deck layers peeking out above the playlist card.
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Container(
          height: 3,
          decoration: BoxDecoration(
            color: AppColors.border.withValues(alpha: 0.55),
            borderRadius: const BorderRadius.vertical(top: Radius.circular(4)),
          ),
        ),
      ),
      const SizedBox(height: 2),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Container(
          height: 4,
          decoration: BoxDecoration(
            color: AppColors.surface2,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(4)),
            border: Border(
              top: BorderSide(color: AppColors.border.withValues(alpha: 0.7)),
            ),
          ),
        ),
      ),
      _ArtworkCard(
        cover: Stack(
          fit: StackFit.expand,
          children: [
            LayoutBuilder(
              builder: (context, c) => PlaylistCover(
                imageUrl: playlist.imageUrl,
                generatedImageUrls: playlist.coverImageUrls,
                size: c.maxWidth,
                borderRadius: BorderRadius.zero,
                placeholderIconSize: 24,
              ),
            ),
            Positioned(
              left: 7,
              bottom: 7,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.72),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.14),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.queue_music_rounded,
                      size: 12,
                      color: AppColors.text,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '${playlist.trackCount}',
                      style: AppText.bodyXS.copyWith(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        color: AppColors.text,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
        title: playlist.name,
        subtitle: context.tr(
          'common.trackCount',
          namedArgs: {'count': '${playlist.trackCount}'},
        ),
        onTap: () => context.goNamed(
          AppRouterNames.playlist,
          pathParameters: {'id': playlist.id},
        ),
      ),
    ],
  );
}

class _NewPlaylistTile extends StatelessWidget {
  const _NewPlaylistTile();

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 9),
    child: _ArtworkCard(
      cover: const Center(
        child: Icon(Icons.add_rounded, size: 28, color: AppColors.textSub),
      ),
      title: context.tr('home.newPlaylist'),
      subtitle: '',
      showPlayOverlay: false,
      onTap: () => showCreatePlaylist(context),
    ),
  );
}

/// Compact 2-column tracklist for Recently Added so individual tracks feel
/// distinct from square New Releases and stacked Playlists.
class _RecentlyAddedShelf extends StatelessWidget {
  const _RecentlyAddedShelf({required this.tracks});

  final List<Track> tracks;

  @override
  Widget build(BuildContext context) {
    final recent = [...tracks]..sort((a, b) => b.addedAt.compareTo(a.addedAt));
    if (recent.isEmpty) return const SizedBox.shrink();
    final visible = recent.take(8).toList(growable: false);
    return Padding(
      padding: const EdgeInsets.only(top: 30),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  context.tr('home.recentlyAdded'),
                  style: AppText.display3.copyWith(
                    fontSize: 19,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.2,
                  ),
                ),
              ),
              TextButton(
                onPressed: () => context.goNamed(AppRouterNames.library),
                child: Text(
                  context.tr('home.viewAll'),
                  style: AppText.bodyXS.copyWith(color: AppColors.textSub),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          LayoutBuilder(
            builder: (context, constraints) {
              final twoCols = constraints.maxWidth >= 680;
              if (!twoCols) {
                return Column(
                  children: [
                    for (final track in visible.take(5))
                      _RecentTrackRow(
                        track: track,
                        onTap: track.isReadyToPlay
                            ? () => _play(context, recent, track)
                            : null,
                      ),
                  ],
                );
              }
              final half = (visible.length / 2).ceil();
              final left = visible.sublist(0, half);
              final right = visible.sublist(half);
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      children: [
                        for (final track in left)
                          _RecentTrackRow(
                            track: track,
                            onTap: track.isReadyToPlay
                                ? () => _play(context, recent, track)
                                : null,
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      children: [
                        for (final track in right)
                          _RecentTrackRow(
                            track: track,
                            onTap: track.isReadyToPlay
                                ? () => _play(context, recent, track)
                                : null,
                          ),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

class _RecentTrackRow extends StatefulWidget {
  const _RecentTrackRow({required this.track, required this.onTap});

  final Track track;
  final VoidCallback? onTap;

  @override
  State<_RecentTrackRow> createState() => _RecentTrackRowState();
}

class _RecentTrackRowState extends State<_RecentTrackRow> {
  bool _hovered = false;

  static String _fmtDuration(Duration d) {
    if (d <= Duration.zero) return '';
    final m = d.inMinutes;
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    final dur = _fmtDuration(widget.track.duration);
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          margin: const EdgeInsets.only(bottom: 4),
          decoration: BoxDecoration(
            color: _hovered && enabled ? AppColors.surface : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(7),
                child: SizedBox(
                  width: 44,
                  height: 44,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      _trackCover(widget.track),
                      if (_hovered && enabled)
                        Container(
                          color: Colors.black.withValues(alpha: 0.48),
                          alignment: Alignment.center,
                          child: const Icon(
                            Icons.play_arrow_rounded,
                            size: 22,
                            color: Colors.white,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      widget.track.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppText.bodyM.copyWith(
                        fontWeight: FontWeight.w600,
                        color: enabled ? AppColors.text : AppColors.muted,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      _artists(widget.track),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppText.bodyXS.copyWith(color: AppColors.textSub),
                    ),
                  ],
                ),
              ),
              if (dur.isNotEmpty) ...[
                const SizedBox(width: 10),
                Text(
                  dur,
                  style: AppText.bodyXS.copyWith(color: AppColors.muted),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Onboarding shown instead of a nearly empty dashboard when there are no
/// tracks yet. Wave and Mood Map stay visible but explain why they're locked.
class _EmptyLibraryHome extends StatelessWidget {
  const _EmptyLibraryHome();

  @override
  Widget build(BuildContext context) {
    final status = context.watch<CloudStatusCubit?>()?.state;
    final loading =
        status != null &&
        (status.kind == CloudStatusKind.checking ||
            (status.signedIn &&
                status.awaitingFirstSync &&
                status.kind == CloudStatusKind.syncing));
    if (loading) {
      return Padding(
        key: const ValueKey('home-syncing-library'),
        padding: const EdgeInsets.symmetric(vertical: 64),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox.square(
                dimension: 24,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(height: 16),
              Text(
                context.tr('home.syncingTitle'),
                style: AppText.display3,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 6),
              Text(
                context.tr('home.syncingDescription'),
                style: AppText.bodyM,
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      );
    }
    final isSignedIn = status?.signedIn == true;
    const accentGlow = Color(0xFF6366F1);

    return Container(
      key: const ValueKey('home-empty-hero'),
      width: double.infinity,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(18),
        color: AppColors.surface,
        border: Border.all(
          color: Colors.white.withValues(alpha: 0.08),
          width: 1,
        ),
        gradient: RadialGradient(
          center: const Alignment(0.78, -0.3),
          radius: 1.35,
          colors: [
            accentGlow.withValues(alpha: 0.22),
            accentGlow.withValues(alpha: 0.05),
            Colors.transparent,
          ],
          stops: const [0.0, 0.48, 1.0],
        ),
      ),
      padding: const EdgeInsets.fromLTRB(28, 28, 28, 26),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  context.tr('home.emptyTitle'),
                  style: AppText.display2.copyWith(
                    fontSize: 26,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.5,
                  ),
                ),
                const SizedBox(height: 8),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 480),
                  child: Text(
                    context.tr('home.emptyDescription'),
                    style: AppText.bodyM.copyWith(
                      color: AppColors.textSub,
                      height: 1.45,
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  children: [
                    FilledButton.icon(
                      key: const ValueKey('home-empty-add-music'),
                      onPressed: () =>
                          context.goNamed(AppRouterNames.importMusic),
                      icon: const Icon(Icons.add_rounded, size: 18),
                      label: Text(context.tr('home.addMusic')),
                    ),
                    if (!isSignedIn)
                      OutlinedButton.icon(
                        key: const ValueKey('home-empty-sign-in'),
                        onPressed: () =>
                            context.goNamed(AppRouterNames.account),
                        icon: const Icon(
                          Icons.person_outline_rounded,
                          size: 17,
                        ),
                        label: Text(context.tr('catalog.signIn')),
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.file_upload_outlined,
                      size: 14,
                      color: AppColors.muted,
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        context.tr('home.dropHint'),
                        style: AppText.bodyXS.copyWith(color: AppColors.muted),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 24),
          Container(
            width: 72,
            height: 72,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: accentGlow.withValues(alpha: 0.14),
              border: Border.all(
                color: accentGlow.withValues(alpha: 0.34),
                width: 1,
              ),
            ),
            child: const Center(
              child: OwlSonicGlyph(
                type: OwlSonicGlyphType.wave,
                size: 32,
                color: AppColors.accent,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
