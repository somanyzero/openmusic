import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/layout/adaptive_presentation.dart';
import 'package:owlsonic/core/services/recommendation/wave_feedback_store.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/domain/entities/playlist.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_like_level.dart';
import 'package:owlsonic/layers/domain/repositories/playlist_repository.dart';
import 'package:owlsonic/layers/presentation/features/playlist/bloc/playlist/playlist_bloc.dart';
import 'package:owlsonic/layers/presentation/features/track/bloc/track/track_bloc.dart';
import 'package:owlsonic/layers/presentation/shared/models/ui_error.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/snackbars/custom_snack_bar.dart';

/// Multi-level like button (Option A):
/// - Tap: toggles [TrackLikeLevel.none] <-> [TrackLikeLevel.liked] (❤️).
/// - Long-press / right-click: opens a compact reaction & quick-playlist menu
///   with ❤️ Liked, 🔥 On repeat, 💎 Masterpiece, up to 3 playlists, and
///   👎 Not my vibe (blocks in Wave).
class TrackLikeButton extends StatelessWidget {
  const TrackLikeButton({
    super.key,
    required this.track,
    this.iconSize = 18,
    this.onLevelChanged,
    this.onQuickAddToPlaylist,
    this.onBlockInWave,
    this.quickPlaylists,
  });

  final Track track;
  final double iconSize;

  /// Optional test/override hooks; when omitted, dispatches to [TrackBloc],
  /// [PlaylistRepository], and [WaveFeedbackStore].
  final ValueChanged<TrackLikeLevel>? onLevelChanged;
  final void Function(PlaylistSummary playlist)? onQuickAddToPlaylist;
  final VoidCallback? onBlockInWave;
  final List<PlaylistSummary>? quickPlaylists;

  static const _likedColor = Color(0xFFFF4D6D);
  static const _repeatColor = Color(0xFFFF8C42);
  static const _masterpieceColor = Color(0xFF60A5FA);

  IconData _iconFor(TrackLikeLevel level) => switch (level) {
    TrackLikeLevel.none => Icons.favorite_border_rounded,
    TrackLikeLevel.liked => Icons.favorite_rounded,
    TrackLikeLevel.onRepeat => Icons.local_fire_department_rounded,
    TrackLikeLevel.masterpiece => Icons.diamond_rounded,
  };

  Color _colorFor(TrackLikeLevel level) => switch (level) {
    TrackLikeLevel.none => AppColors.muted,
    TrackLikeLevel.liked => _likedColor,
    TrackLikeLevel.onRepeat => _repeatColor,
    TrackLikeLevel.masterpiece => _masterpieceColor,
  };

  static String _tr(
    BuildContext context,
    String key,
    String fallback, {
    Map<String, String>? namedArgs,
  }) {
    if (EasyLocalization.of(context) == null) {
      if (namedArgs == null) return fallback;
      var out = fallback;
      for (final entry in namedArgs.entries) {
        out = out.replaceAll('{${entry.key}}', entry.value);
      }
      return out;
    }
    return context.tr(key, namedArgs: namedArgs);
  }

  String _tooltipFor(BuildContext context, TrackLikeLevel level) =>
      switch (level) {
        TrackLikeLevel.none => _tr(
          context,
          'like.likeAction',
          'Like · Right-click for levels',
        ),
        TrackLikeLevel.liked => _tr(context, 'like.liked', 'Liked'),
        TrackLikeLevel.onRepeat => _tr(context, 'like.onRepeat', 'On repeat'),
        TrackLikeLevel.masterpiece => _tr(
          context,
          'like.masterpiece',
          'Masterpiece',
        ),
      };

  void _applyLevel(BuildContext context, TrackLikeLevel next) {
    if (onLevelChanged != null) {
      onLevelChanged!(next);
      return;
    }
    try {
      context.read<TrackBloc>().add(
        SetTrackLikeLevelEvent(trackId: track.id, level: next),
      );
    } on Object {
      // TrackBloc not present in isolated widget tree.
    }
  }

  TrackLikeLevel _resolveLiveLevel(BuildContext context) {
    if (onLevelChanged != null) return track.likeLevel;
    try {
      return context.select<TrackBloc, TrackLikeLevel>((bloc) {
        final state = bloc.state;
        if (state is TrackLoaded) {
          for (final t in state.tracks) {
            if (t.id == track.id) return t.likeLevel;
          }
        }
        return track.likeLevel;
      });
    } on Object {
      return track.likeLevel;
    }
  }

  void _handleTap(BuildContext context, TrackLikeLevel currentLevel) {
    HapticFeedback.lightImpact();
    final next = currentLevel == TrackLikeLevel.none
        ? TrackLikeLevel.liked
        : TrackLikeLevel.none;
    _applyLevel(context, next);
  }

  List<PlaylistSummary> _resolvePlaylists(BuildContext context) {
    if (quickPlaylists != null) return quickPlaylists!.take(3).toList();
    try {
      final state = context.read<PlaylistBloc>().state;
      if (state is PlaylistLoaded) {
        return state.playlists.take(3).toList();
      }
    } on Object {
      // PlaylistBloc not present in isolated widget tree.
    }
    return const [];
  }

  void _openMenu(BuildContext context, TrackLikeLevel currentLevel) {
    HapticFeedback.mediumImpact();
    final playlists = _resolvePlaylists(context);
    final liveTrack = currentLevel == track.likeLevel
        ? track
        : track.copyWith(likeLevel: currentLevel);
    AdaptivePresentation.showPopover<void>(
      context,
      width: 340,
      maxHeight: 480,
      builder: (sheetCtx) => _TrackLikeMenu(
        track: liveTrack,
        playlists: playlists,
        onSelectLevel: (level) {
          Navigator.of(sheetCtx).pop();
          _applyLevel(context, level);
        },
        onAddToPlaylist: (playlist) async {
          Navigator.of(sheetCtx).pop();
          if (onQuickAddToPlaylist != null) {
            onQuickAddToPlaylist!(playlist);
            return;
          }
          if (getIt.isRegistered<PlaylistRepository>()) {
            try {
              await getIt<PlaylistRepository>().addTrackToPlaylist(
                playlist.id,
                track.id,
              );
              if (context.mounted) {
                CustomSnackBar.success(
                  context,
                  _tr(
                    context,
                    'like.addedToPlaylist',
                    'Added to «{name}»',
                    namedArgs: {'name': playlist.name},
                  ),
                );
              }
            } catch (error, stackTrace) {
              if (context.mounted) {
                CustomSnackBar.uiError(
                  context,
                  UiError.fromException(
                    error,
                    stackTrace,
                    operation: 'like.quick_add_to_playlist',
                  ),
                );
              }
            }
          }
        },
        onNotMyVibe: () async {
          Navigator.of(sheetCtx).pop();
          _applyLevel(context, TrackLikeLevel.none);
          if (onBlockInWave != null) {
            onBlockInWave!();
            return;
          }
          if (getIt.isRegistered<WaveFeedbackStore>()) {
            try {
              await getIt<WaveFeedbackStore>().block(track.id);
              if (context.mounted) {
                CustomSnackBar.info(
                  context,
                  _tr(context, 'like.blockedInWave', 'Hidden from Wave'),
                );
              }
            } catch (error, stackTrace) {
              if (context.mounted) {
                CustomSnackBar.uiError(
                  context,
                  UiError.fromException(
                    error,
                    stackTrace,
                    operation: 'like.block_in_wave',
                  ),
                );
              }
            }
          }
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final level = _resolveLiveLevel(context);
    return Tooltip(
      message: _tooltipFor(context, level),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          key: ValueKey('track-like-button-${track.id}'),
          behavior: HitTestBehavior.opaque,
          onTap: () => _handleTap(context, level),
          onLongPress: () => _openMenu(context, level),
          onSecondaryTap: () => _openMenu(context, level),
          child: SizedBox(
            width: 32,
            height: 32,
            child: Center(
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 160),
                child: Icon(
                  _iconFor(level),
                  key: ValueKey(level),
                  size: iconSize,
                  color: _colorFor(level),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TrackLikeMenu extends StatelessWidget {
  const _TrackLikeMenu({
    required this.track,
    required this.playlists,
    required this.onSelectLevel,
    required this.onAddToPlaylist,
    required this.onNotMyVibe,
  });

  final Track track;
  final List<PlaylistSummary> playlists;
  final ValueChanged<TrackLikeLevel> onSelectLevel;
  final ValueChanged<PlaylistSummary> onAddToPlaylist;
  final VoidCallback onNotMyVibe;

  @override
  Widget build(BuildContext context) {
    final desktop =
        Theme.of(context).platform == TargetPlatform.macOS ||
        Theme.of(context).platform == TargetPlatform.windows ||
        Theme.of(context).platform == TargetPlatform.linux;
    return Material(
      color: AppColors.sheetSurface,
      borderRadius: desktop
          ? BorderRadius.circular(AppRadius.m)
          : const BorderRadius.vertical(top: Radius.circular(20)),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: EdgeInsets.fromLTRB(16, desktop ? 14 : 14, 16, 16),
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (!desktop) ...[
                  Center(
                    child: Container(
                      width: 36,
                      height: 4,
                      decoration: BoxDecoration(
                        color: AppColors.borderAct,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                Text(
                  track.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: GoogleFonts.outfit(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: AppColors.text,
                  ),
                ),
                const SizedBox(height: 12),
                _TierTile(
                  key: const ValueKey('like-tier-liked'),
                  icon: Icons.favorite_rounded,
                  color: TrackLikeButton._likedColor,
                  title: TrackLikeButton._tr(context, 'like.liked', 'Liked'),
                  subtitle: TrackLikeButton._tr(
                    context,
                    'like.likedHint',
                    'Saved to Favorites',
                  ),
                  selected: track.likeLevel == TrackLikeLevel.liked,
                  onTap: () => onSelectLevel(TrackLikeLevel.liked),
                ),
                const SizedBox(height: 6),
                _TierTile(
                  key: const ValueKey('like-tier-repeat'),
                  icon: Icons.local_fire_department_rounded,
                  color: TrackLikeButton._repeatColor,
                  title: TrackLikeButton._tr(
                    context,
                    'like.onRepeat',
                    'On repeat',
                  ),
                  subtitle: TrackLikeButton._tr(
                    context,
                    'like.onRepeatHint',
                    'Strong boost in Wave',
                  ),
                  selected: track.likeLevel == TrackLikeLevel.onRepeat,
                  onTap: () => onSelectLevel(TrackLikeLevel.onRepeat),
                ),
                const SizedBox(height: 6),
                _TierTile(
                  key: const ValueKey('like-tier-masterpiece'),
                  icon: Icons.diamond_rounded,
                  color: TrackLikeButton._masterpieceColor,
                  title: TrackLikeButton._tr(
                    context,
                    'like.masterpiece',
                    'Masterpiece',
                  ),
                  subtitle: TrackLikeButton._tr(
                    context,
                    'like.masterpieceHint',
                    'Max Wave priority · protected from Smart Cleanup',
                  ),
                  selected: track.likeLevel == TrackLikeLevel.masterpiece,
                  onTap: () => onSelectLevel(TrackLikeLevel.masterpiece),
                ),
                if (track.likeLevel != TrackLikeLevel.none) ...[
                  const SizedBox(height: 6),
                  ListTile(
                    key: const ValueKey('like-tier-none'),
                    dense: true,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    leading: const Icon(
                      Icons.heart_broken_outlined,
                      size: 18,
                      color: AppColors.textSub,
                    ),
                    title: Text(
                      TrackLikeButton._tr(
                        context,
                        'like.removeLike',
                        'Remove rating',
                      ),
                      style: GoogleFonts.figtree(
                        fontSize: 13,
                        color: AppColors.textSub,
                      ),
                    ),
                    onTap: () => onSelectLevel(TrackLikeLevel.none),
                  ),
                ],
                if (playlists.isNotEmpty) ...[
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 10),
                    child: Divider(height: 1, color: AppColors.border),
                  ),
                  Text(
                    TrackLikeButton._tr(
                      context,
                      'like.quickPlaylists',
                      'Add to playlist',
                    ),
                    style: GoogleFonts.figtree(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: AppColors.muted,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final pl in playlists)
                        ActionChip(
                          avatar: const Icon(
                            Icons.playlist_add_rounded,
                            size: 16,
                            color: AppColors.textSub,
                          ),
                          label: Text(
                            pl.name,
                            style: GoogleFonts.figtree(
                              fontSize: 12,
                              color: AppColors.text,
                            ),
                          ),
                          backgroundColor: AppColors.surface2,
                          side: const BorderSide(color: AppColors.borderAct),
                          onPressed: () => onAddToPlaylist(pl),
                        ),
                    ],
                  ),
                ],
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 10),
                  child: Divider(height: 1, color: AppColors.border),
                ),
                ListTile(
                  key: const ValueKey('like-not-my-vibe'),
                  dense: true,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                  leading: const Icon(
                    Icons.thumb_down_off_alt_rounded,
                    size: 18,
                    color: AppColors.muted,
                  ),
                  title: Text(
                    TrackLikeButton._tr(
                      context,
                      'like.notMyVibe',
                      'Not my vibe',
                    ),
                    style: GoogleFonts.figtree(
                      fontSize: 13,
                      color: AppColors.textSub,
                    ),
                  ),
                  onTap: onNotMyVibe,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _TierTile extends StatelessWidget {
  const _TierTile({
    super.key,
    required this.icon,
    required this.color,
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final Color color;
  final String title;
  final String subtitle;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: selected ? color.withValues(alpha: 0.14) : AppColors.surface2,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: selected ? color.withValues(alpha: 0.5) : AppColors.border,
            ),
          ),
          child: Row(
            children: [
              Icon(icon, color: color, size: 20),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: GoogleFonts.figtree(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: AppColors.text,
                      ),
                    ),
                    Text(
                      subtitle,
                      style: GoogleFonts.figtree(
                        fontSize: 12,
                        color: AppColors.textSub,
                      ),
                    ),
                  ],
                ),
              ),
              if (selected) Icon(Icons.check_rounded, size: 18, color: color),
            ],
          ),
        ),
      ),
    );
  }
}
