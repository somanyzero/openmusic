import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/layout/adaptive_presentation.dart';
import 'package:owlsonic/core/layout/app_layout.dart';
import 'package:owlsonic/core/services/lyrics/lyrics_resolver.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_lyrics.dart';
import 'package:owlsonic/layers/domain/repositories/track_lyrics_repository.dart';
import 'package:owlsonic/layers/domain/services/synced_lyrics_timeline.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/lyrics/player_lyrics_cubit.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';

Future<void> showPlayerLyricsSheet(BuildContext context) {
  final playerBloc = context.read<PlayerBloc>();
  final desktop = AppLayout.isDesktopPlatform;
  return AdaptivePresentation.showSurface<void>(
    context,
    maxWidth: 560,
    maxHeight: 680,
    builder: (_) => BlocProvider.value(
      value: playerBloc,
      child: Material(
        color: AppColors.sheetSurface,
        borderRadius: desktop
            ? null
            : const BorderRadius.vertical(top: Radius.circular(AppRadius.xl)),
        clipBehavior: Clip.antiAlias,
        child: const _PlayerLyricsSheet(),
      ),
    ),
  );
}

class _PlayerLyricsSheet extends StatelessWidget {
  const _PlayerLyricsSheet();

  @override
  Widget build(BuildContext context) {
    final screenHeight = MediaQuery.sizeOf(context).height;
    final bottomPad = MediaQuery.paddingOf(context).bottom;
    final desktop = AppLayout.isDesktopPlatform;
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: screenHeight * 0.72,
        minHeight: screenHeight * 0.45,
      ),
      child: Column(
        children: [
          if (!desktop) ...[
            const SizedBox(height: 12),
            Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: AppColors.muted2,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ],
          Padding(
            padding: EdgeInsets.fromLTRB(24, desktop ? 18 : 16, 16, 12),
            child: Row(
              children: [
                Text(
                  context.tr('lyrics.title').toUpperCase(),
                  style: AppText.label,
                ),
                const Spacer(),
                IconButton(
                  tooltip: context.tr('common.close'),
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(
                    Icons.close_rounded,
                    size: 18,
                    color: AppColors.textSub,
                  ),
                ),
              ],
            ),
          ),
          const Divider(height: 1, color: AppColors.border),
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(bottom: bottomPad),
              child: const PlayerLyricsPane(
                padding: EdgeInsets.fromLTRB(24, 16, 24, 24),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Self-contained lyrics pane bound to the active [PlayerBloc] track.
class PlayerLyricsPane extends StatefulWidget {
  const PlayerLyricsPane({
    super.key,
    this.cubit,
    this.padding = const EdgeInsets.symmetric(vertical: 12),
  });

  final PlayerLyricsCubit? cubit;
  final EdgeInsetsGeometry padding;

  @override
  State<PlayerLyricsPane> createState() => _PlayerLyricsPaneState();
}

class _PlayerLyricsPaneState extends State<PlayerLyricsPane> {
  PlayerLyricsCubit? _ownedCubit;

  PlayerLyricsCubit? get _cubit => widget.cubit ?? _ownedCubit;

  @override
  void initState() {
    super.initState();
    if (widget.cubit == null && getIt.isRegistered<TrackLyricsRepository>()) {
      final resolver = getIt.isRegistered<LyricsResolver>()
          ? getIt<LyricsResolver>()
          : null;
      _ownedCubit = PlayerLyricsCubit(
        repository: getIt<TrackLyricsRepository>(),
        resolveTrack: resolver?.resolve,
        resolveTrackWithForce: resolver?.resolve,
        resolveTransientTrack: resolver?.resolveTransient,
      );
    }
    final track = context.read<PlayerBloc>().state.currentTrack;
    unawaited(_cubit?.loadForTrack(track));
  }

  @override
  void dispose() {
    unawaited(_ownedCubit?.close());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cubit = _cubit;
    if (cubit == null) {
      return Center(
        child: Text(
          context.tr('lyrics.empty'),
          style: AppText.bodyM,
          textAlign: TextAlign.center,
        ),
      );
    }
    return BlocListener<PlayerBloc, PlayerState>(
      listenWhen: (prev, curr) =>
          prev.currentTrack?.id != curr.currentTrack?.id,
      listener: (context, playerState) {
        unawaited(cubit.loadForTrack(playerState.currentTrack));
      },
      child: BlocBuilder<PlayerLyricsCubit, PlayerLyricsState>(
        bloc: cubit,
        builder: (context, state) {
          final currentTrack = context.select<PlayerBloc, Track?>(
            (bloc) => bloc.state.currentTrack,
          );
          if (currentTrack == null) {
            return Center(
              child: Text(
                context.tr('player.nothingPlaying'),
                style: AppText.bodyM,
              ),
            );
          }
          switch (state.status) {
            case PlayerLyricsStatus.idle:
            case PlayerLyricsStatus.loading:
              return const Center(
                key: ValueKey('player-lyrics-loading'),
                child: CircularProgressIndicator(
                  color: AppColors.accent,
                  strokeWidth: 1.5,
                ),
              );
            case PlayerLyricsStatus.instrumental:
              return _LyricsStatusMessage(
                key: const ValueKey('player-lyrics-instrumental'),
                icon: Icons.piano_rounded,
                message: context.tr('lyrics.instrumental'),
              );
            case PlayerLyricsStatus.unavailableForSource:
              return _LyricsStatusMessage(
                key: const ValueKey('player-lyrics-unavailable'),
                icon: Icons.lyrics_outlined,
                message: context.tr('lyrics.libraryOnly'),
              );
            case PlayerLyricsStatus.notFound:
              return _LyricsStatusMessage(
                key: const ValueKey('player-lyrics-empty'),
                icon: Icons.lyrics_outlined,
                message: context.tr('lyrics.empty'),
                onRetry: () =>
                    cubit.loadForTrack(currentTrack, forceRetry: true),
              );
            case PlayerLyricsStatus.failed:
              return _LyricsStatusMessage(
                key: const ValueKey('player-lyrics-failed'),
                icon: Icons.error_outline_rounded,
                message: context.tr('lyrics.failed'),
                onRetry: () =>
                    cubit.loadForTrack(currentTrack, forceRetry: true),
              );
            case PlayerLyricsStatus.ready:
              if (state.isSynced) {
                return _SyncedLyricsBody(
                  key: ValueKey('synced-lyrics-${state.trackId}'),
                  timeline: state.timeline!,
                  source: state.lyrics?.source,
                  padding: widget.padding,
                );
              }
              return _PlainLyricsBody(
                key: ValueKey('plain-lyrics-${state.trackId}'),
                lines: state.plainLines,
                source: state.lyrics?.source,
                padding: widget.padding,
              );
          }
        },
      ),
    );
  }
}

class _LyricsStatusMessage extends StatelessWidget {
  const _LyricsStatusMessage({
    super.key,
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
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 28, color: AppColors.muted),
            const SizedBox(height: 12),
            Text(message, style: AppText.bodyM, textAlign: TextAlign.center),
            if (onRetry != null) ...[
              const SizedBox(height: 12),
              TextButton(
                key: const ValueKey('player-lyrics-retry'),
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

class _SyncedLyricsBody extends StatefulWidget {
  const _SyncedLyricsBody({
    super.key,
    required this.timeline,
    required this.source,
    required this.padding,
  });

  final SyncedLyricsTimeline timeline;
  final LyricsSource? source;
  final EdgeInsetsGeometry padding;

  @override
  State<_SyncedLyricsBody> createState() => _SyncedLyricsBodyState();
}

class _SyncedLyricsBodyState extends State<_SyncedLyricsBody> {
  late List<GlobalKey> _lineKeys = _createKeys();
  int _lastScrolledIndex = -1;
  DateTime? _manualScrollUntil;

  List<GlobalKey> _createKeys() =>
      List.generate(widget.timeline.lines.length, (_) => GlobalKey());

  @override
  void didUpdateWidget(covariant _SyncedLyricsBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.timeline != widget.timeline) {
      _lineKeys = _createKeys();
      _lastScrolledIndex = -1;
      _manualScrollUntil = null;
    }
  }

  void _scrollToActive(int index) {
    if (index < 0 || index >= _lineKeys.length || index == _lastScrolledIndex) {
      return;
    }
    final pauseUntil = _manualScrollUntil;
    if (pauseUntil != null && DateTime.now().isBefore(pauseUntil)) {
      return;
    }
    _lastScrolledIndex = index;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || index >= _lineKeys.length) return;
      final lineContext = _lineKeys[index].currentContext;
      if (lineContext != null) {
        unawaited(
          Scrollable.ensureVisible(
            lineContext,
            alignment: 0.35,
            duration: AppAnim.normal,
            curve: Curves.easeOutCubic,
          ),
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return BlocSelector<PlayerBloc, PlayerState, int>(
      selector: (state) => widget.timeline.activeIndexAt(state.position),
      builder: (context, activeIndex) {
        _scrollToActive(activeIndex);
        return NotificationListener<UserScrollNotification>(
          onNotification: (notification) {
            if (notification.direction != ScrollDirection.idle) {
              _manualScrollUntil = DateTime.now().add(
                const Duration(seconds: 4),
              );
            }
            return false;
          },
          child: SingleChildScrollView(
            padding: widget.padding,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (var i = 0; i < widget.timeline.lines.length; i++)
                  _SyncedLineTile(
                    key: _lineKeys[i],
                    line: widget.timeline.lines[i],
                    isActive: i == activeIndex,
                    isPast: activeIndex > i,
                    onTap: () {
                      _manualScrollUntil = null;
                      context.read<PlayerBloc>().add(
                        PlayerSeeked(widget.timeline.lines[i].timestamp),
                      );
                    },
                  ),
                if (widget.source != null) ...[
                  const SizedBox(height: 16),
                  _SourceCaption(source: widget.source!),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

class _SyncedLineTile extends StatelessWidget {
  const _SyncedLineTile({
    super.key,
    required this.line,
    required this.isActive,
    required this.isPast,
    required this.onTap,
  });

  final SyncedLyricLine line;
  final bool isActive;
  final bool isPast;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(AppRadius.s),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
        child: AnimatedDefaultTextStyle(
          duration: AppAnim.fast,
          style: AppText.bodyL.copyWith(
            fontSize: isActive ? 17 : 15,
            fontWeight: isActive ? FontWeight.w600 : FontWeight.w400,
            color: isActive
                ? AppColors.text
                : (isPast ? AppColors.muted : AppColors.textSub),
            height: 1.4,
          ),
          child: Text(line.text),
        ),
      ),
    );
  }
}

class _PlainLyricsBody extends StatelessWidget {
  const _PlainLyricsBody({
    super.key,
    required this.lines,
    required this.source,
    required this.padding,
  });

  final List<String> lines;
  final LyricsSource? source;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: padding,
      children: [
        SelectableText(
          lines.join('\n'),
          style: AppText.bodyL.copyWith(color: AppColors.text, height: 1.6),
        ),
        if (source != null) ...[
          const SizedBox(height: 16),
          _SourceCaption(source: source!),
        ],
      ],
    );
  }
}

class _SourceCaption extends StatelessWidget {
  const _SourceCaption({required this.source});

  final LyricsSource source;

  @override
  Widget build(BuildContext context) {
    final label = switch (source) {
      LyricsSource.embedded => context.tr('lyrics.sourceEmbedded'),
      LyricsSource.sidecarLrc => context.tr('lyrics.sourceSidecar'),
      LyricsSource.cloudCache => 'OwlSonic',
      LyricsSource.lrclib => 'LRCLIB',
      LyricsSource.netease => 'NetEase',
      LyricsSource.lyricsOvh => 'Lyrics.ovh',
    };
    return Text(
      context.tr('lyrics.sourceLabel', namedArgs: {'source': label}),
      style: AppText.bodyXS.copyWith(color: AppColors.muted),
    );
  }
}
