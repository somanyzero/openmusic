import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:owlsonic/core/layout/app_layout.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';
import 'package:owlsonic/layers/presentation/features/artist_catalog/ui/artist_catalog_screen.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/features/player/ui/widgets/progress_line.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/cached_image.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/owlsonic_glyph.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/track_like_button.dart';

/// Persistent playback bar: track + like on the left, transport + seek in the
/// centre, lyrics + queue + volume on the right.
class DesktopPlayerBar extends StatelessWidget {
  const DesktopPlayerBar({
    super.key,
    required this.onOpenPlayer,
    required this.onToggleContext,
    required this.contextOpen,
    required this.onToggleSidebar,
    required this.sidebarOpen,
    this.onToggleLyrics,
    this.lyricsOpen = false,
  });

  final VoidCallback onOpenPlayer;
  final VoidCallback onToggleContext;
  final bool contextOpen;
  final VoidCallback onToggleSidebar;
  final bool sidebarOpen;
  final VoidCallback? onToggleLyrics;
  final bool lyricsOpen;

  @override
  Widget build(BuildContext context) => BlocBuilder<PlayerBloc, PlayerState>(
    buildWhen: (prev, curr) =>
        prev.currentTrack != curr.currentTrack ||
        prev.isPlaying != curr.isPlaying ||
        prev.isLoading != curr.isLoading ||
        prev.isShuffleEnabled != curr.isShuffleEnabled ||
        prev.loopMode != curr.loopMode ||
        prev.hasPrev != curr.hasPrev ||
        prev.hasNext != curr.hasNext ||
        prev.volume != curr.volume,
    builder: (context, state) {
      final track = state.currentTrack;
      final bloc = context.read<PlayerBloc>();
      return Container(
        height: AppLayout.desktopPlayerHeight,
        padding: const EdgeInsets.symmetric(horizontal: 20),
        decoration: const BoxDecoration(
          color: AppColors.surface,
          border: Border(top: BorderSide(color: AppColors.border)),
        ),
        child: Row(
          children: [
            Expanded(
              flex: 3,
              child: track == null
                  ? Text(
                      context.tr('player.nothingPlaying'),
                      style: AppText.bodyXS,
                    )
                  : Row(
                      children: [
                        InkWell(
                          borderRadius: BorderRadius.circular(6),
                          onTap: onOpenPlayer,
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(6),
                            child: CachedImage(
                              url: track.imageUrl,
                              size: 52,
                              fallback: const Icon(
                                Icons.music_note_rounded,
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
                              InkWell(
                                borderRadius: BorderRadius.circular(4),
                                onTap: onOpenPlayer,
                                child: Text(
                                  track.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: AppText.bodyL,
                                ),
                              ),
                              if (track.artists.isNotEmpty)
                                _HoverArtistLink(
                                  label: track.artists
                                      .map((a) => a.name)
                                      .join(', '),
                                  onTap: () =>
                                      openArtistForTrack(context, track),
                                ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 4),
                        TrackLikeButton(
                          key: ValueKey('player-bar-like-${track.id}'),
                          track: track,
                          iconSize: 18,
                        ),
                      ],
                    ),
            ),
            Expanded(
              flex: 4,
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 560),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          _button(
                            Icons.shuffle,
                            context.tr('player.shuffle'),
                            track == null
                                ? null
                                : () => bloc.add(PlayerShuffleToggled()),
                            selected: state.isShuffleEnabled,
                          ),
                          _button(
                            Icons.skip_previous_rounded,
                            context.tr('player.previous'),
                            state.hasPrev
                                ? () => bloc.add(PlayerSkippedPrevious())
                                : null,
                            size: 22,
                          ),
                          Stack(
                            alignment: Alignment.center,
                            children: [
                              _button(
                                state.isPlaying
                                    ? Icons.pause_circle_filled_rounded
                                    : Icons.play_circle_fill_rounded,
                                state.isPlaying
                                    ? context.tr('player.pause')
                                    : context.tr('player.play'),
                                track == null
                                    ? null
                                    : () => bloc.add(PlayerPlayPauseToggled()),
                                size: 34,
                                prominent: true,
                              ),
                              if (state.isLoading && track != null)
                                const IgnorePointer(
                                  child: RepaintBoundary(
                                    child: SizedBox(
                                      width: 36,
                                      height: 36,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: AppColors.accent,
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          _button(
                            Icons.skip_next_rounded,
                            context.tr('player.next'),
                            state.hasNext
                                ? () => bloc.add(PlayerSkippedNext())
                                : null,
                            size: 22,
                          ),
                          _button(
                            state.loopMode == PlaybackLoopMode.one
                                ? Icons.repeat_one
                                : Icons.repeat,
                            state.loopMode == PlaybackLoopMode.one
                                ? context.tr('player.repeatOne')
                                : context.tr('player.repeat'),
                            track == null
                                ? null
                                : () => bloc.add(PlayerRepeatCycled()),
                            selected: state.loopMode != PlaybackLoopMode.off,
                          ),
                        ],
                      ),
                      const _DesktopSeekRow(),
                    ],
                  ),
                ),
              ),
            ),
            Expanded(
              flex: 3,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  if (onToggleLyrics != null)
                    IconButton(
                      key: const ValueKey('player-bar-lyrics-toggle'),
                      tooltip: context.tr('lyrics.title'),
                      onPressed: onToggleLyrics,
                      icon: Icon(
                        Icons.lyrics_outlined,
                        size: 19,
                        color: lyricsOpen ? AppColors.accent : AppColors.textSub,
                      ),
                    ),
                  IconButton(
                    tooltip: context.tr('player.queueToggle'),
                    onPressed: onToggleContext,
                    icon: OwlSonicGlyph(
                      type: OwlSonicGlyphType.queue,
                      color: contextOpen && !lyricsOpen
                          ? AppColors.text
                          : AppColors.textSub,
                    ),
                  ),
                  IconButton(
                    tooltip: context.tr('player.sidebarToggle'),
                    onPressed: onToggleSidebar,
                    icon: Icon(
                      Icons.view_sidebar_outlined,
                      size: 20,
                      color: sidebarOpen ? AppColors.text : AppColors.textSub,
                    ),
                  ),
                  const Icon(
                    Icons.volume_up_outlined,
                    size: 18,
                    color: AppColors.textSub,
                  ),
                  Flexible(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 104),
                      child: SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: 2,
                          thumbShape: const RoundSliderThumbShape(
                            enabledThumbRadius: 5,
                          ),
                          overlayShape: const RoundSliderOverlayShape(
                            overlayRadius: 12,
                          ),
                        ),
                        child: Slider(
                          value: state.volume.clamp(0.0, 1.0),
                          onChanged: (value) =>
                              bloc.add(PlayerVolumeChanged(value)),
                          semanticFormatterCallback: (value) =>
                              '${context.tr('player.volume')} '
                              '${(value * 100).round()}%',
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    },
  );

  static Widget _button(
    IconData icon,
    String tooltip,
    VoidCallback? action, {
    bool selected = false,
    bool prominent = false,
    double size = 18,
  }) => IconButton(
    tooltip: tooltip,
    onPressed: action,
    visualDensity: VisualDensity.compact,
    icon: Icon(
      icon,
      size: size,
      color: selected || prominent ? AppColors.text : AppColors.textSub,
    ),
  );

  static String _format(Duration value) {
    final minutes = value.inMinutes;
    final seconds = value.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }
}

class _DesktopSeekRow extends StatelessWidget {
  const _DesktopSeekRow();

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: BlocBuilder<PlayerBloc, PlayerState>(
      buildWhen: (prev, curr) =>
          prev.position != curr.position ||
          prev.duration != curr.duration ||
          (prev.currentTrack == null) != (curr.currentTrack == null),
      builder: (context, state) {
        final hasTrack = state.currentTrack != null;
        return Row(
          children: [
            SizedBox(
              width: 40,
              child: Text(
                DesktopPlayerBar._format(state.position),
                style: AppText.bodyXS,
              ),
            ),
            Expanded(
              child: SizedBox(
                height: 14,
                child: ProgressLine(
                  progress: state.progress.clamp(0.0, 1.0),
                  onSeek: !hasTrack
                      ? null
                      : (progress) {
                          final clamped = progress.clamp(0.0, 1.0);
                          context.read<PlayerBloc>().add(
                            PlayerSeeked(
                              Duration(
                                milliseconds:
                                    (state.duration.inMilliseconds * clamped)
                                        .round(),
                              ),
                            ),
                          );
                        },
                ),
              ),
            ),
            SizedBox(
              width: 40,
              child: Text(
                DesktopPlayerBar._format(state.duration),
                textAlign: TextAlign.end,
                style: AppText.bodyXS,
              ),
            ),
          ],
        );
      },
    ),
    );
  }
}

class _HoverArtistLink extends StatefulWidget {
  const _HoverArtistLink({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  State<_HoverArtistLink> createState() => _HoverArtistLinkState();
}

class _HoverArtistLinkState extends State<_HoverArtistLink> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: Text(
          widget.label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: AppText.bodyXS.copyWith(
            color: _hovered ? AppColors.text : AppColors.textSub,
            decoration: _hovered
                ? TextDecoration.underline
                : TextDecoration.none,
            decorationColor: AppColors.text,
          ),
        ),
      ),
    );
  }
}
