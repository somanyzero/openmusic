import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/presentation/features/player/ui/widgets/player_lyrics_view.dart';
import 'package:owlsonic/layers/presentation/shared/playback/shared_save_button.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:go_router/go_router.dart';
import 'package:owlsonic/core/app_router/app_router_names.dart';
import 'package:owlsonic/core/layout/adaptive_presentation.dart';
import 'package:owlsonic/core/layout/app_layout.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/domain/entities/artist.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';
import 'package:owlsonic/layers/presentation/features/artist_catalog/bloc/artist_catalog_cubit.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/cached_image.dart';
import 'package:owlsonic/layers/presentation/features/player/ui/widgets/progress_line.dart';
import 'package:owlsonic/layers/presentation/features/track/ui/widgets/sheets/track_context_sheets.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/owlsonic_glyph.dart';

class PlayerScreen extends StatelessWidget {
  const PlayerScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<PlayerBloc, PlayerState>(
      buildWhen: (prev, curr) =>
          prev.currentTrack != curr.currentTrack ||
          prev.isLoading != curr.isLoading ||
          prev.isPlaying != curr.isPlaying ||
          prev.loopMode != curr.loopMode ||
          prev.isShuffleEnabled != curr.isShuffleEnabled ||
          prev.shuffleIndices != curr.shuffleIndices ||
          prev.queue != curr.queue ||
          prev.currentIndex != curr.currentIndex,
      builder: (context, state) {
        final track = state.currentTrack;
        if (track == null) return const _EmptyState();
        if (AppLayout.isDesktopPlatform) {
          return _DesktopPlayerBody(state: state, track: track);
        }
        return SingleChildScrollView(
          child: _PlayerBody(state: state, track: track),
        );
      },
    );
  }
}

class _DesktopPlayerBody extends StatefulWidget {
  const _DesktopPlayerBody({required this.state, required this.track});
  final PlayerState state;
  final Track track;

  @override
  State<_DesktopPlayerBody> createState() => _DesktopPlayerBodyState();
}

class _DesktopPlayerBodyState extends State<_DesktopPlayerBody> {
  bool _showLyrics = false;

  List<({Track track, int originalIndex})> _orderedItems(PlayerState state) {
    final shuffle = state.shuffleIndices;
    final indices =
        state.isShuffleEnabled &&
            shuffle != null &&
            shuffle.length == state.queue.length
        ? shuffle
        : List.generate(state.queue.length, (i) => i);
    return [for (final i in indices) (track: state.queue[i], originalIndex: i)];
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final track = widget.track;
    final ordered = _orderedItems(state);
    return Padding(
      padding: const EdgeInsets.all(32),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final artworkSize = (constraints.maxWidth * .42)
              .clamp(160.0, 360.0)
              .clamp(0.0, constraints.maxHeight);
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _Artwork(
                track: track,
                size: artworkSize,
                isLoading: state.isLoading,
              ),
              const SizedBox(width: 36),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(child: _TrackMeta(track: track)),
                        _MoreBtn(track: track),
                      ],
                    ),
                    const SizedBox(height: 36),
                    const _SeekBar(),
                    const SizedBox(height: 24),
                    _ControlsRow(state: state),
                    const SizedBox(height: 24),
                    Wrap(
                      spacing: 8,
                      children: [
                        ChoiceChip(
                          key: const ValueKey('player-tab-queue'),
                          label: Text(context.tr('player.upNext')),
                          selected: !_showLyrics,
                          onSelected: (_) =>
                              setState(() => _showLyrics = false),
                        ),
                        ChoiceChip(
                          key: const ValueKey('player-tab-lyrics'),
                          label: Text(context.tr('lyrics.title')),
                          selected: _showLyrics,
                          onSelected: (_) => setState(() => _showLyrics = true),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Expanded(
                      child: _showLyrics
                          ? const PlayerLyricsPane()
                          : ListView.builder(
                              itemCount: ordered.length,
                              itemBuilder: (context, index) {
                                final item = ordered[index];
                                final next = item.track;
                                return ListTile(
                                  dense: true,
                                  selected:
                                      item.originalIndex == state.currentIndex,
                                  contentPadding: EdgeInsets.zero,
                                  title: Text(
                                    next.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: Text(
                                    next.artists.map((a) => a.name).join(', '),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  onTap: () => context.read<PlayerBloc>().add(
                                    PlayerTrackSelected(
                                      index: item.originalIndex,
                                    ),
                                  ),
                                );
                              },
                            ),
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState();

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 200,
      child: Center(
        child: Text(context.tr('player.nothingPlaying'), style: AppText.bodyM),
      ),
    );
  }
}

class _PlayerBody extends StatelessWidget {
  final PlayerState state;
  final Track track;

  const _PlayerBody({required this.state, required this.track});

  @override
  Widget build(BuildContext context) {
    final screenWidth = MediaQuery.sizeOf(context).width;
    final artworkSize = (screenWidth * 0.78).clamp(240.0, 340.0);

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const SizedBox(height: 12),
        const _DragHandle(),
        const SizedBox(height: 28),

        _Artwork(track: track, size: artworkSize, isLoading: state.isLoading),
        const SizedBox(height: 28),

        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.screenH),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: _TrackMeta(track: track)),
              const SizedBox(width: 8),
              _MoreBtn(track: track),
            ],
          ),
        ),
        const SizedBox(height: 24),

        const Padding(
          padding: EdgeInsets.symmetric(horizontal: AppSpacing.screenH),
          child: _SeekBar(),
        ),
        const SizedBox(height: 28),

        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xl),
          child: _ControlsRow(state: state),
        ),
        const SizedBox(height: 20),

        Wrap(
          spacing: 12,
          runSpacing: 8,
          alignment: WrapAlignment.center,
          children: [
            _QueueButton(hasQueue: state.queue.isNotEmpty),
            const _LyricsButton(),
          ],
        ),
        const SizedBox(height: 16),
      ],
    );
  }
}

class _DragHandle extends StatelessWidget {
  const _DragHandle();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 36,
      height: 4,
      decoration: BoxDecoration(
        color: AppColors.muted2,
        borderRadius: BorderRadius.circular(2),
      ),
    );
  }
}

class _Artwork extends StatelessWidget {
  final Track track;
  final double size;
  final bool isLoading;

  const _Artwork({
    required this.track,
    required this.size,
    required this.isLoading,
  });

  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      duration: AppAnim.fast,
      transitionBuilder: (child, animation) =>
          FadeTransition(opacity: animation, child: child),
      child: Container(
        key: ValueKey(track.imageUrl ?? track.id),
        width: size,
        height: size,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(AppRadius.l),
          color: AppColors.surface,
          boxShadow: AppShadows.cover,
        ),
        clipBehavior: Clip.hardEdge,
        child: _ArtworkContent(track: track, isLoading: isLoading, size: size),
      ),
    );
  }
}

class _ArtworkContent extends StatelessWidget {
  final Track track;
  final bool isLoading;
  final double size;

  const _ArtworkContent({
    required this.track,
    required this.isLoading,
    required this.size,
  });

  @override
  Widget build(BuildContext context) {
    if (isLoading) {
      return Container(
        color: AppColors.surface,
        child: const Center(
          child: CircularProgressIndicator(
            color: AppColors.muted,
            strokeWidth: 1.5,
          ),
        ),
      );
    }
    if (track.imageUrl != null) {
      return CachedImage(url: track.imageUrl, size: size);
    }
    return Container(
      color: AppColors.surface,
      child: const Center(
        child: Icon(
          Icons.music_note_rounded,
          color: AppColors.muted2,
          size: 48,
        ),
      ),
    );
  }
}

class _TrackMeta extends StatelessWidget {
  final Track track;

  const _TrackMeta({required this.track});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          track.title,
          style: GoogleFonts.outfit(
            fontSize: 22,
            fontWeight: FontWeight.w700,
            letterSpacing: -0.5,
            color: AppColors.text,
          ),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        if (track.artists.isNotEmpty) ...[
          const SizedBox(height: 4),
          PlayerArtistLinks(
            artists: track.artists,
            onArtistTap: (artist) => _openArtist(context, artist, track),
          ),
        ],
        // A shared song can be saved without being downloaded.
        if (track.sharedAssetRef case final asset?)
          Align(
            alignment: Alignment.centerLeft,
            child: SharedSaveButton(assetId: asset.assetId),
          ),
      ],
    );
  }

  void _openArtist(BuildContext context, Artist artist, Track track) {
    final router = GoRouter.of(context);
    final navigator = Navigator.of(context);
    if (navigator.canPop()) navigator.pop();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      router.pushNamed(
        AppRouterNames.artistCatalog,
        queryParameters: {'artist': artist.name, 'seed': track.id},
        extra: ArtistCatalogRouteArgs(
          artistName: artist.name,
          seedTrack: track,
        ),
      );
    });
  }
}

class PlayerArtistLinks extends StatelessWidget {
  const PlayerArtistLinks({
    super.key,
    required this.artists,
    required this.onArtistTap,
  });

  final List<Artist> artists;
  final ValueChanged<Artist> onArtistTap;

  @override
  Widget build(BuildContext context) => Wrap(
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      for (var index = 0; index < artists.length; index++) ...[
        Semantics(
          button: true,
          child: InkWell(
            key: ValueKey('player-artist-${artists[index].id}'),
            borderRadius: BorderRadius.circular(4),
            onTap: () => onArtistTap(artists[index]),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Text(artists[index].name, style: AppText.bodyM),
            ),
          ),
        ),
        if (index != artists.length - 1) Text(', ', style: AppText.bodyM),
      ],
    ],
  );
}

class _SeekBar extends StatelessWidget {
  const _SeekBar();

  String _fmt(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<PlayerBloc, PlayerState>(
      buildWhen: (prev, curr) =>
          prev.position != curr.position || prev.duration != curr.duration,
      builder: (context, state) => Column(
        children: [
          ProgressLine(
            progress: state.progress.clamp(0.0, 1.0),
            onSeek: (value) {
              final clamped = value.clamp(0.0, 1.0);
              final pos = Duration(
                milliseconds: (state.duration.inMilliseconds * clamped).round(),
              );
              context.read<PlayerBloc>().add(PlayerSeeked(pos));
            },
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(_fmt(state.position), style: AppText.bodyXS),
              Text(_fmt(state.duration), style: AppText.bodyXS),
            ],
          ),
        ],
      ),
    );
  }
}

class _ControlsRow extends StatelessWidget {
  final PlayerState state;

  const _ControlsRow({required this.state});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        _ShuffleBtn(enabled: state.isShuffleEnabled),
        _SkipBtn(
          icon: Icons.skip_previous_rounded,
          enabled: state.hasPrev,
          onTap: () => context.read<PlayerBloc>().add(PlayerSkippedPrevious()),
        ),
        _PlayBtn(isPlaying: state.isPlaying),
        _SkipBtn(
          icon: Icons.skip_next_rounded,
          enabled: state.hasNext,
          onTap: () => context.read<PlayerBloc>().add(PlayerSkippedNext()),
        ),
        _RepeatBtn(mode: state.loopMode),
      ],
    );
  }
}

class _ShuffleBtn extends StatelessWidget {
  final bool enabled;

  const _ShuffleBtn({required this.enabled});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: () => context.read<PlayerBloc>().add(PlayerShuffleToggled()),
      behavior: HitTestBehavior.opaque,
      child: SizedBox(
        width: 44,
        height: 44,
        child: Center(
          child: Icon(
            Icons.shuffle_rounded,
            color: enabled ? AppColors.text : AppColors.muted,
            size: 20,
          ),
        ),
      ),
    );
  }
}

class _RepeatBtn extends StatelessWidget {
  final PlaybackLoopMode mode;

  const _RepeatBtn({required this.mode});

  @override
  Widget build(BuildContext context) {
    final isActive = mode != PlaybackLoopMode.off;
    final icon = mode == PlaybackLoopMode.one
        ? Icons.repeat_one_rounded
        : Icons.repeat_rounded;

    return GestureDetector(
      onTap: () => context.read<PlayerBloc>().add(PlayerRepeatCycled()),
      behavior: HitTestBehavior.opaque,
      child: SizedBox(
        width: 44,
        height: 44,
        child: Center(
          child: Icon(
            icon,
            color: isActive ? AppColors.text : AppColors.muted,
            size: 20,
          ),
        ),
      ),
    );
  }
}

class _SkipBtn extends StatelessWidget {
  final IconData icon;
  final bool enabled;
  final VoidCallback onTap;

  const _SkipBtn({
    required this.icon,
    required this.enabled,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: enabled ? onTap : null,
      behavior: HitTestBehavior.opaque,
      child: SizedBox(
        width: 44,
        height: 44,
        child: Center(
          child: Icon(
            icon,
            color: enabled ? AppColors.text : AppColors.muted2,
            size: 28,
          ),
        ),
      ),
    );
  }
}

class _PlayBtn extends StatelessWidget {
  final bool isPlaying;

  const _PlayBtn({required this.isPlaying});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: () => context.read<PlayerBloc>().add(PlayerPlayPauseToggled()),
      child: AnimatedContainer(
        duration: AppAnim.fast,
        width: 64,
        height: 64,
        decoration: BoxDecoration(
          color: AppColors.accent,
          shape: BoxShape.circle,
          boxShadow: AppShadows.playButtonGlow(
            intensity: isPlaying ? 1.0 : 0.4,
          ),
        ),
        child: Icon(
          isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
          color: AppColors.bg,
          size: 30,
        ),
      ),
    );
  }
}

class _MoreBtn extends StatelessWidget {
  final Track track;

  const _MoreBtn({required this.track});

  @override
  Widget build(BuildContext context) {
    return IconButton(
      onPressed: () => showPlayerTrackActions(context, track),
      tooltip: context.tr('player.moreActions'),
      constraints: const BoxConstraints.tightFor(width: 44, height: 44),
      padding: EdgeInsets.zero,
      icon: const Icon(
        Icons.more_horiz_rounded,
        color: AppColors.muted,
        size: 24,
      ),
    );
  }
}

class _QueueButton extends StatelessWidget {
  final bool hasQueue;

  const _QueueButton({required this.hasQueue});

  @override
  Widget build(BuildContext context) {
    if (!hasQueue) return const SizedBox.shrink();
    return Semantics(
      button: true,
      label: context.tr('player.queue'),
      child: OutlinedButton.icon(
        key: const ValueKey('player-open-queue'),
        onPressed: () => _showQueue(context),
        icon: const OwlSonicGlyph(
          type: OwlSonicGlyphType.queue,
          size: 18,
          color: AppColors.textSub,
        ),
        label: Text(
          context.tr('player.queue').toUpperCase(),
          style: AppText.label,
        ),
        style: OutlinedButton.styleFrom(
          foregroundColor: AppColors.textSub,
          side: const BorderSide(color: AppColors.borderAct),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        ),
      ),
    );
  }

  void _showQueue(BuildContext context) {
    final bloc = context.read<PlayerBloc>();
    AdaptivePresentation.showSurface<void>(
      context,
      maxWidth: 520,
      maxHeight: 660,
      builder: (ctx) => BlocProvider.value(
        value: bloc,
        child: const Material(
          color: AppColors.sheetSurface,
          child: _QueueSheet(),
        ),
      ),
    );
  }
}

class _LyricsButton extends StatelessWidget {
  const _LyricsButton();

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: context.tr('lyrics.title'),
      child: OutlinedButton.icon(
        key: const ValueKey('player-open-lyrics'),
        onPressed: () => showPlayerLyricsSheet(context),
        icon: const Icon(
          Icons.lyrics_outlined,
          size: 16,
          color: AppColors.textSub,
        ),
        label: Text(
          context.tr('lyrics.title').toUpperCase(),
          style: AppText.label,
        ),
        style: OutlinedButton.styleFrom(
          foregroundColor: AppColors.textSub,
          side: const BorderSide(color: AppColors.borderAct),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        ),
      ),
    );
  }
}

class _QueueSheet extends StatelessWidget {
  const _QueueSheet();

  List<({Track track, int originalIndex})> _orderedItems(PlayerState state) {
    final queue = state.queue;
    final shuffleIndices = state.shuffleIndices;
    final indices =
        state.isShuffleEnabled &&
            shuffleIndices != null &&
            shuffleIndices.length == queue.length
        ? shuffleIndices
        : List.generate(queue.length, (i) => i);
    return [for (final i in indices) (track: queue[i], originalIndex: i)];
  }

  int _currentDisplayIndex(
    List<({Track track, int originalIndex})> items,
    int currentIndex,
  ) {
    return items.indexWhere((e) => e.originalIndex == currentIndex);
  }

  @override
  Widget build(BuildContext context) {
    final screenHeight = MediaQuery.sizeOf(context).height;
    final bottomPad = MediaQuery.paddingOf(context).bottom;
    final desktop = AppLayout.isDesktopPlatform;

    return BlocBuilder<PlayerBloc, PlayerState>(
      buildWhen: (prev, curr) =>
          prev.queue != curr.queue ||
          prev.currentIndex != curr.currentIndex ||
          prev.isShuffleEnabled != curr.isShuffleEnabled ||
          prev.shuffleIndices != curr.shuffleIndices,
      builder: (context, state) {
        final items = _orderedItems(state);
        final currentDisplayIdx = _currentDisplayIndex(
          items,
          state.currentIndex,
        );

        return ConstrainedBox(
          constraints: BoxConstraints(maxHeight: screenHeight * 0.65),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!desktop) ...[
                const SizedBox(height: 12),
                const _DragHandle(),
              ],
              SizedBox(height: desktop ? 20 : 16),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.screenH,
                ),
                child: Row(
                  children: [
                    Text(
                      context.tr('player.upNext').toUpperCase(),
                      style: AppText.label,
                    ),
                    if (state.isShuffleEnabled) ...[
                      const SizedBox(width: 6),
                      const Icon(
                        Icons.shuffle_rounded,
                        color: AppColors.muted,
                        size: 11,
                      ),
                    ],
                    const Spacer(),
                    Text(
                      context.tr(
                        'common.trackCount',
                        namedArgs: {'count': state.queue.length.toString()},
                      ),
                      style: AppText.bodyXS,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              Flexible(
                child: ListView.builder(
                  padding: EdgeInsets.fromLTRB(
                    AppSpacing.l,
                    4,
                    AppSpacing.l,
                    bottomPad + 16,
                  ),
                  itemCount: items.length,
                  itemBuilder: (ctx, i) {
                    final item = items[i];
                    return _QueueItem(
                      track: item.track,
                      isCurrent: i == currentDisplayIdx,
                      onTap: () {
                        ctx.read<PlayerBloc>().add(
                          PlayerTrackSelected(index: item.originalIndex),
                        );
                        Navigator.of(ctx).pop();
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _QueueItem extends StatelessWidget {
  final Track track;
  final bool isCurrent;
  final VoidCallback onTap;

  const _QueueItem({
    required this.track,
    required this.isCurrent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 8),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(AppRadius.s),
          color: isCurrent ? AppColors.surface2 : Colors.transparent,
        ),
        child: Row(
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(AppRadius.xs),
                color: AppColors.surface2,
              ),
              clipBehavior: Clip.hardEdge,
              child: track.imageUrl != null
                  ? CachedImage(url: track.imageUrl, size: 40)
                  : const Center(
                      child: Icon(
                        Icons.music_note_rounded,
                        color: AppColors.muted2,
                        size: 16,
                      ),
                    ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    track.title,
                    style: GoogleFonts.outfit(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.2,
                      color: AppColors.text,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    track.artists.map((a) => a.name).join(', '),
                    style: AppText.bodyXS,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            if (isCurrent)
              const Icon(
                Icons.equalizer_rounded,
                color: AppColors.muted,
                size: 16,
              ),
          ],
        ),
      ),
    );
  }
}
