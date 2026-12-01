import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:owlsonic/core/layout/app_layout.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';
import 'package:owlsonic/layers/presentation/features/artist_catalog/ui/artist_catalog_screen.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/cached_image.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/owlsonic_glyph.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/track_like_button.dart';

/// Persistent desktop playback bar:
/// - Left: artwork (hover-expand), title/artist, and adjacent multi-level like.
/// - Center: transport controls with active dot indicators + precision scrub bar.
/// - Right: lyrics & queue toggles, clickable mute + matching volume bar, expand.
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
        padding: const EdgeInsets.symmetric(horizontal: 18),
        decoration: const BoxDecoration(
          color: AppColors.surface,
          border: Border(top: BorderSide(color: AppColors.border)),
        ),
        child: Row(
          children: [
            // ── Left: Now Playing ────────────────────────────────────────
            Expanded(
              flex: 3,
              child: track == null
                  ? Text(
                      context.tr('player.nothingPlaying'),
                      style: AppText.bodyXS.copyWith(color: AppColors.muted),
                    )
                  : Row(
                      children: [
                        _HoverArtwork(
                          imageUrl: track.imageUrl,
                          onTap: onOpenPlayer,
                        ),
                        const SizedBox(width: 12),
                        Flexible(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              _HoverTitleLink(
                                label: track.title,
                                onTap: onOpenPlayer,
                              ),
                              if (track.artists.isNotEmpty) ...[
                                const SizedBox(height: 1),
                                _HoverArtistLink(
                                  label: track.artists
                                      .map((a) => a.name)
                                      .join(', '),
                                  onTap: () =>
                                      openArtistForTrack(context, track),
                                ),
                              ],
                            ],
                          ),
                        ),
                        const SizedBox(width: 10),
                        TrackLikeButton(
                          key: ValueKey('player-bar-like-${track.id}'),
                          track: track,
                          iconSize: 18,
                        ),
                      ],
                    ),
            ),

            // ── Center: Transport + Scrub Bar ────────────────────────────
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
                          _BarIconButton(
                            tooltip: context.tr('player.shuffle'),
                            onPressed: track == null
                                ? null
                                : () => bloc.add(PlayerShuffleToggled()),
                            active: state.isShuffleEnabled,
                            showActiveDot: true,
                            icon: Icons.shuffle_rounded,
                            size: 18,
                          ),
                          const SizedBox(width: 4),
                          _BarIconButton(
                            tooltip: context.tr('player.previous'),
                            onPressed: state.hasPrev
                                ? () => bloc.add(PlayerSkippedPrevious())
                                : null,
                            icon: Icons.skip_previous_rounded,
                            size: 23,
                          ),
                          const SizedBox(width: 8),
                          _PlayPauseButton(
                            isPlaying: state.isPlaying,
                            isLoading: state.isLoading && track != null,
                            tooltip: state.isPlaying
                                ? context.tr('player.pause')
                                : context.tr('player.play'),
                            onPressed: track == null
                                ? null
                                : () => bloc.add(PlayerPlayPauseToggled()),
                          ),
                          const SizedBox(width: 8),
                          _BarIconButton(
                            tooltip: context.tr('player.next'),
                            onPressed: state.hasNext
                                ? () => bloc.add(PlayerSkippedNext())
                                : null,
                            icon: Icons.skip_next_rounded,
                            size: 23,
                          ),
                          const SizedBox(width: 4),
                          _BarIconButton(
                            tooltip: state.loopMode == PlaybackLoopMode.one
                                ? context.tr('player.repeatOne')
                                : context.tr('player.repeat'),
                            onPressed: track == null
                                ? null
                                : () => bloc.add(PlayerRepeatCycled()),
                            active: state.loopMode != PlaybackLoopMode.off,
                            showActiveDot: true,
                            icon: state.loopMode == PlaybackLoopMode.one
                                ? Icons.repeat_one_rounded
                                : Icons.repeat_rounded,
                            size: 18,
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      const _DesktopSeekRow(),
                    ],
                  ),
                ),
              ),
            ),

            // ── Right: Lyrics, Queue, Volume, Expand ─────────────────────
            Expanded(
              flex: 3,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  if (onToggleLyrics != null)
                    _BarIconButton(
                      key: const ValueKey('player-bar-lyrics-toggle'),
                      tooltip: context.tr('lyrics.title'),
                      onPressed: onToggleLyrics,
                      active: lyricsOpen,
                      showActiveDot: true,
                      icon: Icons.lyrics_outlined,
                      size: 19,
                    ),
                  _BarIconButton(
                    tooltip: context.tr('player.queueToggle'),
                    onPressed: onToggleContext,
                    active: contextOpen && !lyricsOpen,
                    showActiveDot: true,
                    customChild: (color) => OwlSonicGlyph(
                      type: OwlSonicGlyphType.queue,
                      size: 19,
                      color: color,
                    ),
                  ),
                  const SizedBox(width: 2),
                  Flexible(
                    child: _DesktopVolumeControl(
                      volume: state.volume.clamp(0.0, 1.0),
                      onChanged: (v) => bloc.add(PlayerVolumeChanged(v)),
                    ),
                  ),
                  const SizedBox(width: 4),
                  _BarIconButton(
                    tooltip: context.tr('player.expandPlayer'),
                    onPressed: track == null ? null : onOpenPlayer,
                    icon: Icons.open_in_full_rounded,
                    size: 16,
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    },
  );

  static String _format(Duration value) {
    final minutes = value.inMinutes;
    final seconds = value.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }
}

// ── Left Artwork with subtle hover scrim + expand glyph ──────────────────────

class _HoverArtwork extends StatefulWidget {
  const _HoverArtwork({required this.imageUrl, required this.onTap});

  final String? imageUrl;
  final VoidCallback onTap;

  @override
  State<_HoverArtwork> createState() => _HoverArtworkState();
}

class _HoverArtworkState extends State<_HoverArtwork> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: Container(
          width: 52,
          height: 52,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(6),
            border: Border.all(
              color: Colors.white.withValues(alpha: 0.08),
              width: 1,
            ),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(5),
            child: Stack(
              fit: StackFit.expand,
              children: [
                CachedImage(
                  url: widget.imageUrl,
                  size: 52,
                  fallback: const ColoredBox(
                    color: AppColors.surface2,
                    child: Icon(
                      Icons.music_note_rounded,
                      color: AppColors.muted,
                      size: 22,
                    ),
                  ),
                ),
                AnimatedOpacity(
                  duration: const Duration(milliseconds: 140),
                  opacity: _hovered ? 1 : 0,
                  child: ColoredBox(
                    color: Colors.black.withValues(alpha: 0.48),
                    child: const Center(
                      child: Icon(
                        Icons.open_in_full_rounded,
                        size: 16,
                        color: AppColors.accent,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ── Play / Pause circular button with hover & press scale ────────────────────

class _PlayPauseButton extends StatefulWidget {
  const _PlayPauseButton({
    required this.isPlaying,
    required this.isLoading,
    required this.tooltip,
    required this.onPressed,
  });

  final bool isPlaying;
  final bool isLoading;
  final String tooltip;
  final VoidCallback? onPressed;

  @override
  State<_PlayPauseButton> createState() => _PlayPauseButtonState();
}

class _PlayPauseButtonState extends State<_PlayPauseButton> {
  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onPressed != null;
    final scale = !enabled
        ? 1.0
        : _pressed
        ? 0.94
        : _hovered
        ? 1.06
        : 1.0;

    return Tooltip(
      message: widget.tooltip,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() {
          _hovered = false;
          _pressed = false;
        }),
        child: GestureDetector(
          onTapDown: enabled ? (_) => setState(() => _pressed = true) : null,
          onTapUp: enabled
              ? (_) {
                  setState(() => _pressed = false);
                  widget.onPressed?.call();
                }
              : null,
          onTapCancel: () => setState(() => _pressed = false),
          child: AnimatedScale(
            duration: const Duration(milliseconds: 120),
            curve: Curves.easeOutCubic,
            scale: scale,
            child: SizedBox(
              width: 38,
              height: 38,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  AnimatedContainer(
                    duration: const Duration(milliseconds: 140),
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: enabled
                          ? AppColors.accent
                          : AppColors.disabled.withValues(alpha: 0.5),
                      boxShadow: _hovered && enabled
                          ? const [
                              BoxShadow(
                                color: Color(0x33FFFFFF),
                                blurRadius: 10,
                                spreadRadius: 1,
                              ),
                            ]
                          : null,
                    ),
                    child: Icon(
                      widget.isPlaying
                          ? Icons.pause_rounded
                          : Icons.play_arrow_rounded,
                      size: 21,
                      color: AppColors.bg,
                    ),
                  ),
                  if (widget.isLoading)
                    const IgnorePointer(
                      child: RepaintBoundary(
                        child: SizedBox(
                          width: 38,
                          height: 38,
                          child: CircularProgressIndicator(
                            strokeWidth: 1.8,
                            color: AppColors.accent,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ── Uniform desktop bar icon button with hover + optional active dot ─────────

class _BarIconButton extends StatefulWidget {
  const _BarIconButton({
    super.key,
    required this.tooltip,
    required this.onPressed,
    this.icon,
    this.customChild,
    this.size = 18,
    this.active = false,
    this.showActiveDot = false,
  }) : assert(icon != null || customChild != null);

  final String tooltip;
  final VoidCallback? onPressed;
  final IconData? icon;
  final Widget Function(Color color)? customChild;
  final double size;
  final bool active;
  final bool showActiveDot;

  @override
  State<_BarIconButton> createState() => _BarIconButtonState();
}

class _BarIconButtonState extends State<_BarIconButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onPressed != null;
    final color = !enabled
        ? AppColors.disabled
        : widget.active
        ? AppColors.accent
        : _hovered
        ? AppColors.text
        : AppColors.textSub;

    return Tooltip(
      message: widget.tooltip,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onPressed,
          child: SizedBox(
            width: 34,
            height: 34,
            child: Stack(
              alignment: Alignment.center,
              children: [
                AnimatedSwitcher(
                  duration: const Duration(milliseconds: 120),
                  child: widget.customChild != null
                      ? widget.customChild!(color)
                      : Icon(
                          widget.icon,
                          key: ValueKey(widget.icon),
                          size: widget.size,
                          color: color,
                        ),
                ),
                if (widget.showActiveDot)
                  Positioned(
                    bottom: 2,
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 150),
                      width: widget.active ? 4 : 0,
                      height: widget.active ? 4 : 0,
                      decoration: const BoxDecoration(
                        shape: BoxShape.circle,
                        color: AppColors.accent,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ── Precision centered seek row with tabular timecodes & live drag preview ───

class _DesktopSeekRow extends StatefulWidget {
  const _DesktopSeekRow();

  @override
  State<_DesktopSeekRow> createState() => _DesktopSeekRowState();
}

class _DesktopSeekRowState extends State<_DesktopSeekRow> {
  double? _scrubProgress;

  static const _tabularStyle = TextStyle(
    fontFeatures: [FontFeature.tabularFigures()],
  );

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
          final displayPosition = _scrubProgress != null
              ? Duration(
                  milliseconds:
                      (state.duration.inMilliseconds * _scrubProgress!).round(),
                )
              : state.position;
          final timeStyle = AppText.bodyXS
              .copyWith(color: AppColors.muted, fontSize: 11, height: 1)
              .merge(_tabularStyle);

          return Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              SizedBox(
                width: 38,
                child: Text(
                  DesktopPlayerBar._format(displayPosition),
                  style: _scrubProgress != null
                      ? timeStyle.copyWith(color: AppColors.text)
                      : timeStyle,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _DesktopScrubBar(
                  value: state.progress.clamp(0.0, 1.0),
                  enabled: hasTrack,
                  onScrubbing: (v) => setState(() => _scrubProgress = v),
                  onChanged: !hasTrack
                      ? null
                      : (progress) {
                          setState(() => _scrubProgress = null);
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
              const SizedBox(width: 6),
              SizedBox(
                width: 38,
                child: Text(
                  DesktopPlayerBar._format(state.duration),
                  textAlign: TextAlign.end,
                  style: timeStyle,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

// ── Clickable Mute/Unmute + matching desktop scrub bar for Volume ────────────

class _DesktopVolumeControl extends StatefulWidget {
  const _DesktopVolumeControl({required this.volume, required this.onChanged});

  final double volume;
  final ValueChanged<double> onChanged;

  @override
  State<_DesktopVolumeControl> createState() => _DesktopVolumeControlState();
}

class _DesktopVolumeControlState extends State<_DesktopVolumeControl> {
  double _lastNonZeroVolume = 0.7;

  IconData _volumeIcon(double v) {
    if (v <= 0.001) return Icons.volume_off_rounded;
    if (v < 0.5) return Icons.volume_down_rounded;
    return Icons.volume_up_rounded;
  }

  void _toggleMute() {
    if (widget.volume > 0.001) {
      _lastNonZeroVolume = widget.volume;
      widget.onChanged(0.0);
    } else {
      widget.onChanged(_lastNonZeroVolume.clamp(0.15, 1.0));
    }
  }

  @override
  Widget build(BuildContext context) {
    final isMuted = widget.volume <= 0.001;
    if (!isMuted) {
      _lastNonZeroVolume = widget.volume;
    }

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _BarIconButton(
          key: const ValueKey('player-bar-mute-toggle'),
          tooltip: isMuted
              ? context.tr('player.unmute')
              : context.tr('player.mute'),
          onPressed: _toggleMute,
          icon: _volumeIcon(widget.volume),
          size: 19,
        ),
        const SizedBox(width: 2),
        Flexible(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 92),
            child: Semantics(
              label: context.tr('player.volume'),
              value: '${(widget.volume * 100).round()}%',
              child: _DesktopScrubBar(
                value: widget.volume,
                enabled: true,
                liveUpdate: true,
                onChanged: widget.onChanged,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

// ── Shared precision desktop scrub bar (Seek & Volume) ───────────────────────

class _DesktopScrubBar extends StatefulWidget {
  const _DesktopScrubBar({
    required this.value,
    required this.enabled,
    this.onChanged,
    this.onScrubbing,
    this.liveUpdate = false,
  });

  final double value;
  final bool enabled;
  final ValueChanged<double>? onChanged;
  final ValueChanged<double?>? onScrubbing;

  /// When true (e.g. volume), emits [onChanged] continuously during drag.
  final bool liveUpdate;

  @override
  State<_DesktopScrubBar> createState() => _DesktopScrubBarState();
}

class _DesktopScrubBarState extends State<_DesktopScrubBar> {
  bool _hovered = false;
  double? _dragValue;

  double get _effectiveValue => (_dragValue ?? widget.value).clamp(0.0, 1.0);
  bool get _active => widget.enabled && (_hovered || _dragValue != null);

  double _ratioFromDx(double dx, double width) =>
      width <= 0 ? 0.0 : (dx / width).clamp(0.0, 1.0);

  void _handleDragStart(DragStartDetails d, double width) {
    if (!widget.enabled) return;
    final next = _ratioFromDx(d.localPosition.dx, width);
    setState(() => _dragValue = next);
    widget.onScrubbing?.call(next);
    if (widget.liveUpdate) widget.onChanged?.call(next);
  }

  void _handleDragUpdate(DragUpdateDetails d, double width) {
    if (!widget.enabled) return;
    final next = _ratioFromDx(d.localPosition.dx, width);
    setState(() => _dragValue = next);
    widget.onScrubbing?.call(next);
    if (widget.liveUpdate) widget.onChanged?.call(next);
  }

  void _handleDragEnd() {
    final finalValue = _dragValue;
    setState(() => _dragValue = null);
    widget.onScrubbing?.call(null);
    if (finalValue != null && !widget.liveUpdate) {
      widget.onChanged?.call(finalValue);
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final fillWidth = width * _effectiveValue;
        final barHeight = _active ? 4.5 : 3.5;

        return MouseRegion(
          cursor: widget.enabled
              ? SystemMouseCursors.click
              : SystemMouseCursors.basic,
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: widget.enabled
                ? (d) => widget.onChanged?.call(
                    _ratioFromDx(d.localPosition.dx, width),
                  )
                : null,
            onHorizontalDragStart: (d) => _handleDragStart(d, width),
            onHorizontalDragUpdate: (d) => _handleDragUpdate(d, width),
            onHorizontalDragEnd: (_) => _handleDragEnd(),
            onHorizontalDragCancel: _handleDragEnd,
            child: SizedBox(
              height: 18,
              child: Stack(
                clipBehavior: Clip.none,
                alignment: Alignment.centerLeft,
                children: [
                  // Background track
                  AnimatedContainer(
                    duration: const Duration(milliseconds: 120),
                    height: barHeight,
                    width: width,
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                  // Active fill
                  AnimatedContainer(
                    duration: _dragValue != null
                        ? Duration.zero
                        : const Duration(milliseconds: 120),
                    height: barHeight,
                    width: fillWidth,
                    decoration: BoxDecoration(
                      color: _active
                          ? AppColors.accent
                          : Colors.white.withValues(alpha: 0.72),
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                  // Hover / drag thumb
                  Positioned(
                    left: (fillWidth - 5.5).clamp(-5.5, width - 5.5),
                    child: AnimatedScale(
                      duration: const Duration(milliseconds: 120),
                      curve: Curves.easeOutCubic,
                      scale: _active ? 1.0 : 0.0,
                      child: Container(
                        width: 11,
                        height: 11,
                        decoration: const BoxDecoration(
                          shape: BoxShape.circle,
                          color: AppColors.accent,
                          boxShadow: [
                            BoxShadow(
                              color: Color(0x55000000),
                              blurRadius: 4,
                              offset: Offset(0, 1),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

// ── Hover Title & Artist links ───────────────────────────────────────────────

class _HoverTitleLink extends StatefulWidget {
  const _HoverTitleLink({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  State<_HoverTitleLink> createState() => _HoverTitleLinkState();
}

class _HoverTitleLinkState extends State<_HoverTitleLink> {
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
          style: AppText.bodyL.copyWith(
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
