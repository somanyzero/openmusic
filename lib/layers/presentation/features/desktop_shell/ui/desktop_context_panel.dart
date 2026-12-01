import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:owlsonic/core/layout/app_layout.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/presentation/features/album/ui/album_screen.dart';
import 'package:owlsonic/layers/presentation/features/artist_catalog/ui/artist_catalog_screen.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/features/player/ui/widgets/player_lyrics_view.dart';
import 'package:owlsonic/layers/presentation/shared/blocs/music_analysis_status/music_analysis_status_cubit.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/cached_image.dart';

/// Right-hand context pane: details of the current track, queue, and lyrics.
class DesktopContextPanel extends StatefulWidget {
  const DesktopContextPanel({
    super.key,
    required this.onClose,
    this.showLyrics,
    this.onShowLyricsChanged,
  });

  final VoidCallback onClose;
  final bool? showLyrics;
  final ValueChanged<bool>? onShowLyricsChanged;

  @override
  State<DesktopContextPanel> createState() => _DesktopContextPanelState();
}

class _DesktopContextPanelState extends State<DesktopContextPanel> {
  late bool _showLyrics = widget.showLyrics ?? false;

  @override
  void didUpdateWidget(covariant DesktopContextPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.showLyrics != null && widget.showLyrics != _showLyrics) {
      _showLyrics = widget.showLyrics!;
    }
  }

  void _setShowLyrics(bool value) {
    if (_showLyrics != value) {
      setState(() => _showLyrics = value);
    }
    widget.onShowLyricsChanged?.call(value);
  }

  List<({Track track, int originalIndex})> _orderedQueue(PlayerState state) {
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
  Widget build(BuildContext context) => Container(
    width: AppLayout.contextPanelWidth,
    decoration: const BoxDecoration(
      color: AppColors.surface,
      border: Border(left: BorderSide(color: AppColors.border)),
    ),
    child: BlocBuilder<PlayerBloc, PlayerState>(
      buildWhen: (prev, curr) =>
          prev.currentTrack != curr.currentTrack ||
          prev.queue != curr.queue ||
          prev.currentIndex != curr.currentIndex ||
          prev.isShuffleEnabled != curr.isShuffleEnabled ||
          prev.shuffleIndices != curr.shuffleIndices,
      builder: (context, state) {
        final track = state.currentTrack;
        final ordered = _orderedQueue(state);
        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 8, 6),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      context.tr('player.nowPlaying').toUpperCase(),
                      style: AppText.label,
                    ),
                  ),
                  IconButton(
                    tooltip: context.tr('common.close'),
                    onPressed: widget.onClose,
                    icon: const Icon(Icons.close, size: 18),
                  ),
                ],
              ),
            ),
            if (track != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                child: Container(
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    color: AppColors.surface2,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: AppColors.border),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: _ContextSegmentButton(
                          key: const ValueKey('context-tab-queue'),
                          label: context.tr('player.queue'),
                          selected: !_showLyrics,
                          onTap: () => _setShowLyrics(false),
                        ),
                      ),
                      Expanded(
                        child: _ContextSegmentButton(
                          key: const ValueKey('context-tab-lyrics'),
                          label: context.tr('lyrics.title'),
                          selected: _showLyrics,
                          onTap: () => _setShowLyrics(true),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            Expanded(
              child: AnimatedSwitcher(
                duration: AppAnim.desktopTab,
                switchInCurve: AppAnim.desktopCurve,
                switchOutCurve: AppAnim.desktopExitCurve,
                child: _showLyrics && track != null
                    ? const PlayerLyricsPane(
                        key: ValueKey('context-pane-lyrics'),
                        padding: EdgeInsets.fromLTRB(20, 8, 20, 20),
                      )
                    : CustomScrollView(
                        key: const ValueKey('context-pane-queue'),
                        slivers: [
                          SliverPadding(
                            padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                            sliver: SliverToBoxAdapter(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  if (track == null)
                                    Padding(
                                      padding: const EdgeInsets.symmetric(
                                        vertical: 40,
                                      ),
                                      child: Center(
                                        child: Text(
                                          context.tr('context.nothingSelected'),
                                          textAlign: TextAlign.center,
                                          style: AppText.bodyM,
                                        ),
                                      ),
                                    )
                                  else
                                    _NowPlayingDetails(track: track),
                                  const SizedBox(height: 24),
                                  Text(
                                    context.tr('player.queue').toUpperCase(),
                                    style: AppText.label,
                                  ),
                                  const SizedBox(height: 8),
                                  if (ordered.isEmpty)
                                    Padding(
                                      padding: const EdgeInsets.symmetric(
                                        vertical: 12,
                                      ),
                                      child: Text(
                                        context.tr('context.queueEmpty'),
                                        style: AppText.bodyM,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                          if (ordered.isNotEmpty)
                            SliverPadding(
                              padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                              sliver: SliverList.builder(
                                itemCount: ordered.length,
                                itemBuilder: (context, index) {
                                  final item = ordered[index];
                                  return _QueueRow(
                                    track: item.track,
                                    current:
                                        item.originalIndex ==
                                        state.currentIndex,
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
            ),
          ],
        );
      },
    ),
  );
}

class _ContextSegmentButton extends StatelessWidget {
  const _ContextSegmentButton({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => AnimatedContainer(
    duration: AppAnim.desktopTab,
    curve: AppAnim.desktopCurve,
    decoration: BoxDecoration(
      color: selected ? AppColors.surface3 : Colors.transparent,
      borderRadius: BorderRadius.circular(7),
    ),
    child: Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(7),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 7),
          child: Center(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppText.bodyS.copyWith(
                color: selected ? AppColors.text : AppColors.textSub,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

class _NowPlayingDetails extends StatelessWidget {
  const _NowPlayingDetails({required this.track});

  final Track track;

  @override
  Widget build(BuildContext context) {
    final artists = track.artists.map((a) => a.name).join(', ');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        AspectRatio(
          aspectRatio: 1,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(AppRadius.m),
            child: ColoredBox(
              color: AppColors.surface2,
              child: LayoutBuilder(
                builder: (context, c) => CachedImage(
                  url: track.imageUrl,
                  size: c.maxWidth,
                  fallback: const Icon(
                    Icons.music_note_rounded,
                    size: 40,
                    color: AppColors.muted,
                  ),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 16),
        Text(
          track.title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: AppText.display3,
        ),
        if (artists.isNotEmpty) ...[
          const SizedBox(height: 4),
          InkWell(
            borderRadius: BorderRadius.circular(4),
            onTap: () => openArtistForTrack(context, track),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Text(
                artists,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppText.bodyM.copyWith(
                  decoration: TextDecoration.underline,
                  decorationColor: AppColors.muted,
                ),
              ),
            ),
          ),
        ],
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            InkWell(
              key: const ValueKey('context-go-to-artist'),
              borderRadius: BorderRadius.circular(AppRadius.s),
              onTap: () => openArtistForTrack(context, track),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: AppColors.surface2,
                  borderRadius: BorderRadius.circular(AppRadius.s),
                  border: Border.all(color: AppColors.border),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.person_outline_rounded,
                      size: 15,
                      color: AppColors.textSub,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      context.tr('artistCatalog.goToArtist'),
                      style: AppText.bodyXS.copyWith(color: AppColors.text),
                    ),
                    const SizedBox(width: 4),
                    const Icon(
                      Icons.chevron_right_rounded,
                      size: 15,
                      color: AppColors.muted,
                    ),
                  ],
                ),
              ),
            ),
            InkWell(
              key: const ValueKey('context-go-to-album'),
              borderRadius: BorderRadius.circular(AppRadius.s),
              onTap: () => openAlbumForTrack(context, track),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: AppColors.surface2,
                  borderRadius: BorderRadius.circular(AppRadius.s),
                  border: Border.all(color: AppColors.border),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.album_outlined,
                      size: 15,
                      color: AppColors.textSub,
                    ),
                    const SizedBox(width: 6),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 160),
                      child: Text(
                        track.album != null && track.album!.trim().isNotEmpty
                            ? track.album!
                            : context.tr('album.goToAlbum'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppText.bodyXS.copyWith(color: AppColors.text),
                      ),
                    ),
                    const SizedBox(width: 4),
                    const Icon(
                      Icons.chevron_right_rounded,
                      size: 15,
                      color: AppColors.muted,
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        BlocBuilder<MusicAnalysisStatusCubit, MusicAnalysisStatusState>(
          builder: (context, analysis) {
            final key = analysis.isAnalyzed(track.id)
                ? 'context.analysisReady'
                : analysis.isCloudFailed(track.id)
                ? 'cloud.analysisFailed'
                : analysis.isCloudAnalyzing(track.id) ||
                      (!track.isCloudTrack &&
                          analysis.activeTasks.containsKey(track.id))
                ? 'context.analyzing'
                : null;
            if (key == null) return const SizedBox.shrink();
            return Row(
              children: [
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: key == 'context.analysisReady'
                        ? AppColors.success
                        : AppColors.muted,
                  ),
                ),
                const SizedBox(width: 8),
                Text(context.tr(key), style: AppText.bodyXS),
              ],
            );
          },
        ),
      ],
    );
  }
}

class _QueueRow extends StatelessWidget {
  const _QueueRow({
    required this.track,
    required this.current,
    required this.onTap,
  });

  final Track track;
  final bool current;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => InkWell(
    borderRadius: BorderRadius.circular(8),
    onTap: onTap,
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: CachedImage(
              url: track.imageUrl,
              size: 36,
              fallback: const Icon(
                Icons.music_note_rounded,
                size: 16,
                color: AppColors.muted,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  track.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppText.bodyS.copyWith(
                    color: current ? AppColors.text : AppColors.imageOverlay,
                    fontWeight: current ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
                Text(
                  track.artists.map((a) => a.name).join(', '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppText.bodyXS,
                ),
              ],
            ),
          ),
          if (current)
            const Icon(Icons.equalizer, size: 16, color: AppColors.text),
        ],
      ),
    ),
  );
}
