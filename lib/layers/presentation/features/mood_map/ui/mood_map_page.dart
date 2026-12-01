import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';

import 'package:owlsonic/core/layout/adaptive_presentation.dart';
import 'package:owlsonic/core/layout/app_layout.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/domain/entities/mood_map.dart';
import 'package:owlsonic/layers/domain/entities/wave_session.dart';
import 'package:owlsonic/layers/domain/services/mood_label_policy.dart';
import 'package:owlsonic/layers/presentation/features/mood_map/bloc/mood_map/mood_map_cubit.dart';
import 'package:owlsonic/layers/presentation/features/mood_map/logic/mood_description.dart';
import 'package:owlsonic/layers/presentation/features/mood_map/logic/mood_map_geometry.dart';
import 'package:owlsonic/layers/presentation/features/mood_map/logic/mood_map_view_policy.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/cached_image.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/desktop_state_view.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/snackbars/custom_snack_bar.dart';

/// "Choose a mood": the interactive way to pick what Wave plays. Tapping the
/// map picks a mood; the primary action starts a Wave with it.
class MoodMapPage extends StatelessWidget {
  const MoodMapPage({super.key, this.onEvent, this.pickTarget = false});

  /// When true the page only chooses a mood: the primary action closes the
  /// page with the chosen [MoodPoint] instead of starting playback.
  final bool pickTarget;

  /// Receives the playback events this page raises. Defaults to the app's
  /// [PlayerBloc].
  final ValueChanged<PlayerEvent>? onEvent;

  @override
  Widget build(BuildContext context) {
    final dispatch = onEvent;
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        backgroundColor: AppColors.bg,
        scrolledUnderElevation: 0,
        leading: IconButton(
          tooltip: context.tr('common.back'),
          onPressed: () => pickTarget
              ? Navigator.of(context).maybePop()
              : context.canPop()
              ? context.pop()
              : AdaptivePresentation.close(context),
          icon: const Icon(Icons.keyboard_arrow_left, size: 28),
        ),
        title: Text(context.tr('moodMap.title'), style: AppText.display3),
      ),
      body: BlocBuilder<MoodMapCubit, MoodMapState>(
        bloc: context.read<MoodMapCubit>(),
        builder: (context, state) => switch (state.status) {
          MoodMapStatus.initial || MoodMapStatus.loading =>
            AppLayout.isDesktopPlatform
                ? DesktopStateView(
                    icon: Icons.scatter_plot_outlined,
                    title: context.tr('common.loading'),
                    loading: true,
                  )
                : const Center(child: CircularProgressIndicator()),
          MoodMapStatus.failure => _MoodMapProblem(
            onRetry: context.read<MoodMapCubit>().reload,
          ),
          MoodMapStatus.ready =>
            state.tracks.isEmpty
                ? const _EmptyMoodMap()
                : _MoodMapBody(
                    state: state,
                    onEvent: dispatch,
                    pickTarget: pickTarget,
                  ),
        },
      ),
    );
  }
}

class _MoodMapProblem extends StatelessWidget {
  const _MoodMapProblem({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(AppSpacing.xxl),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.error_outline, size: 36, color: AppColors.muted),
          const SizedBox(height: 12),
          Text(
            context.tr('moodMap.error'),
            style: AppText.bodyM,
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: onRetry,
            child: Text(context.tr('common.retry')),
          ),
        ],
      ),
    ),
  );
}

class _EmptyMoodMap extends StatelessWidget {
  const _EmptyMoodMap();

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(AppSpacing.xxl),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(
            Icons.scatter_plot_rounded,
            size: 42,
            color: AppColors.muted,
          ),
          const SizedBox(height: 12),
          Text(
            context.tr('moodMap.empty'),
            style: AppText.display3,
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 6),
          Text(
            context.tr('moodMap.emptyHint'),
            style: AppText.bodyM,
            textAlign: TextAlign.center,
          ),
        ],
      ),
    ),
  );
}

class MoodMapPanel extends StatelessWidget {
  const MoodMapPanel({
    super.key,
    required this.state,
    required this.onTargetChanged,
  });

  final MoodMapState state;
  final ValueChanged<MoodPoint> onTargetChanged;

  @override
  Widget build(BuildContext context) => AspectRatio(
    aspectRatio: 1,
    child: _MoodMapCanvas(
      state: state,
      onTrackTap: (track) => _MoodMapBody.showTrack(context, track),
      onTrackLongPress: (track) => _MoodMapBody.showTrack(context, track),
      onTargetChanged: onTargetChanged,
    ),
  );
}

/// Tag names come from the analysis model; localize known tags with plain-word fallback.
String _moodTag(BuildContext context, String raw) {
  if (raw.isEmpty) return raw;
  final normalized = raw.trim().toLowerCase();
  final key = 'moodMap.tags.$normalized';
  final translated = context.tr(key);
  if (translated != key) return translated;
  return raw[0].toUpperCase() + raw.substring(1);
}

/// Maps a `(valence, arousal)` coordinate to a subtle quadrant accent color.
Color _quadrantColor(double valence, double arousal) {
  final v = ((valence + 1) / 2).clamp(0.0, 1.0);
  final a = ((arousal + 1) / 2).clamp(0.0, 1.0);
  // Four corners:
  //   dark + calm      -> deep indigo (#6E85FF)
  //   bright + calm    -> soft teal   (#5CE0B8)
  //   dark + energetic -> warm rose   (#FF6B8A)
  //   bright + energ.  -> warm amber  (#FFBE5C)
  const darkCalm = Color(0xFF6E85FF);
  const brightCalm = Color(0xFF5CE0B8);
  const darkEnergetic = Color(0xFFFF6B8A);
  const brightEnergetic = Color(0xFFFFBE5C);
  final bottom = Color.lerp(darkCalm, brightCalm, v)!;
  final top = Color.lerp(darkEnergetic, brightEnergetic, v)!;
  return Color.lerp(bottom, top, a)!;
}

class _MoodMapBody extends StatelessWidget {
  const _MoodMapBody({
    required this.state,
    this.onEvent,
    this.pickTarget = false,
  });

  final MoodMapState state;
  final bool pickTarget;
  final ValueChanged<PlayerEvent>? onEvent;

  void _dispatch(BuildContext context, PlayerEvent event) {
    final callback = onEvent;
    if (callback != null) {
      callback(event);
    } else {
      context.read<PlayerBloc>().add(event);
    }
  }

  /// The primary action: start a Wave around the chosen mood.
  void _playMood(BuildContext context) {
    final valence = state.targetValence;
    final arousal = state.targetArousal;
    if (valence == null || arousal == null) return;
    if (pickTarget) {
      final point = MoodPoint(valence: valence, arousal: arousal);
      if (GoRouter.maybeOf(context)?.canPop() == true) {
        context.pop(point);
      } else {
        Navigator.of(context).pop(point);
      }
      return;
    }
    _dispatch(
      context,
      PlayerMoodWaveStarted(
        targetValence: valence,
        targetArousal: arousal,
        radius: state.radius,
        mode: state.mode,
      ),
    );
    if (!AppLayout.isDesktopPlatform && context.canPop()) {
      context.pop();
    } else {
      CustomSnackBar.success(context, context.tr('moodMap.waveStarted'));
    }
  }

  @override
  Widget build(BuildContext context) {
    if (AppLayout.isDesktopPlatform) {
      return _DesktopMoodMapBody(
        state: state,
        onPlayMood: () => _playMood(context),
        pickTarget: pickTarget,
        onEvent: (event) => _dispatch(context, event),
      );
    }
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: AppSpacing.pageMaxWidth),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          children: [
            AspectRatio(
              aspectRatio: 1.04,
              child: _MoodMapCanvas(
                state: state,
                onTrackTap: (track) => showTrack(
                  context,
                  track,
                  dispatch: (event) => _dispatch(context, event),
                ),
                onTrackLongPress: (track) => showTrack(
                  context,
                  track,
                  dispatch: (event) => _dispatch(context, event),
                ),
                onTargetChanged: (target) => context
                    .read<MoodMapCubit>()
                    .setTarget(target.valence, target.arousal),
              ),
            ),
            if (state.tracks.length < 5) ...[
              const SizedBox(height: 12),
              Text(
                context.tr(
                  'moodMap.sparseHint',
                  namedArgs: {'count': '${state.tracks.length}'},
                ),
                key: const ValueKey('mood-map-sparse-hint'),
                style: AppText.bodyM,
                textAlign: TextAlign.center,
              ),
            ],
            const SizedBox(height: 18),
            _PlayMoodSection(
              state: state,
              onPlay: () => _playMood(context),
              pickTarget: pickTarget,
              onPlayTrack: (entry) {
                final queue = state.nearbyTracks.isEmpty
                    ? [entry.track]
                    : [for (final item in state.nearbyTracks) item.track];
                _dispatch(
                  context,
                  PlayerQueueSet(queue, startTrack: entry.track),
                );
              },
              onSelectTrack: (entry) => showTrack(
                context,
                entry,
                dispatch: (event) => _dispatch(context, event),
              ),
            ),
          ],
        ),
      ),
    );
  }

  static Future<void> showTrack(
    BuildContext pageContext,
    MoodMapTrack entry, {
    ValueChanged<PlayerEvent>? dispatch,
  }) async {
    pageContext.read<MoodMapCubit>().selectTrack(entry.track.id);
    void send(PlayerEvent event) => dispatch != null
        ? dispatch(event)
        : pageContext.read<PlayerBloc>().add(event);
    Widget builder(BuildContext sheetContext) => SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 4, 24, 24),
        child: _TrackMoodDetails(
          entry: entry,
          onPlay: () {
            send(PlayerQueueSet([entry.track], startTrack: entry.track));
            Navigator.pop(sheetContext);
          },
          onStartWave: () {
            send(PlayerTrackWaveStarted(track: entry.track));
            Navigator.pop(sheetContext);
          },
          onReset: entry.hasPersonalPosition
              ? () async {
                  await pageContext.read<MoodMapCubit>().resetPersonalPosition(
                    entry.track.id,
                  );
                  if (sheetContext.mounted) Navigator.pop(sheetContext);
                }
              : null,
        ),
      ),
    );
    if (AppLayout.isDesktopPlatform) {
      await AdaptivePresentation.showSurface<void>(
        pageContext,
        maxWidth: 460,
        maxHeight: 500,
        builder: builder,
      );
    } else {
      await showModalBottomSheet<void>(
        context: pageContext,
        useRootNavigator: true,
        isScrollControlled: true,
        backgroundColor: AppColors.sheetSurface,
        showDragHandle: true,
        builder: builder,
      );
    }
  }
}

/// What the chosen spot on the map means, the reach slider, the primary action,
/// and a live preview of the closest tracks inside the mood circle.
class _PlayMoodSection extends StatelessWidget {
  const _PlayMoodSection({
    required this.state,
    required this.onPlay,
    required this.onPlayTrack,
    required this.onSelectTrack,
    this.pickTarget = false,
  });

  final MoodMapState state;
  final VoidCallback onPlay;
  final ValueChanged<MoodMapTrack> onPlayTrack;
  final ValueChanged<MoodMapTrack> onSelectTrack;
  final bool pickTarget;

  @override
  Widget build(BuildContext context) {
    final valence = state.targetValence;
    final arousal = state.targetArousal;
    final chosen = valence != null && arousal != null;
    final nearby = chosen ? state.nearbyTracks : const <MoodMapTrack>[];
    final accent = chosen ? _quadrantColor(valence, arousal) : AppColors.text;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          chosen
              ? context.tr(
                  MoodDescription.keyFor(valence: valence, arousal: arousal),
                )
              : context.tr('moodMap.targetHint'),
          key: const ValueKey('mood-target-description'),
          style: chosen ? AppText.display3 : AppText.bodyL,
          textAlign: TextAlign.center,
        ),
        if (chosen && nearby.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(
            context.tr(
              'moodMap.nearbyCount',
              namedArgs: {'count': '${nearby.length}'},
            ),
            key: const ValueKey('mood-nearby-count'),
            style: AppText.bodyM.copyWith(color: AppColors.textSub),
            textAlign: TextAlign.center,
          ),
        ],
        if (chosen && !pickTarget) ...[
          const SizedBox(height: 12),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 6,
            runSpacing: 6,
            children: MoodWaveMode.values.map((mode) {
              final selected = state.mode == mode;
              return InkWell(
                key: ValueKey('mood-map-mode-${mode.name}'),
                onTap: () => context.read<MoodMapCubit>().setMode(mode),
                borderRadius: BorderRadius.circular(18),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 11,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: selected
                        ? accent.withValues(alpha: 0.22)
                        : AppColors.surface,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                      color: selected
                          ? accent.withValues(alpha: 0.8)
                          : AppColors.border,
                    ),
                  ),
                  child: Text(
                    context.tr(switch (mode) {
                      MoodWaveMode.stay => 'moodMap.modeStay',
                      MoodWaveMode.explore => 'moodMap.modeExplore',
                      MoodWaveMode.lift => 'moodMap.modeLift',
                      MoodWaveMode.calm => 'moodMap.modeCalm',
                    }),
                    style: AppText.bodyXS.copyWith(
                      color: selected ? AppColors.text : AppColors.textSub,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    ),
                  ),
                ),
              );
            }).toList(growable: false),
          ),
          const SizedBox(height: 6),
          Text(
            context.tr('waveSession.modeDescriptions.${state.mode.name}'),
            key: const ValueKey('mood-map-mode-description'),
            style: AppText.bodyXS.copyWith(color: AppColors.textSub),
            textAlign: TextAlign.center,
          ),
        ],
        const SizedBox(height: 10),
        FilledButton.icon(
          key: const ValueKey('play-this-mood'),
          onPressed: chosen ? onPlay : null,
          icon: Icon(
            pickTarget ? Icons.check_rounded : Icons.play_arrow_rounded,
          ),
          label: Text(
            context.tr(pickTarget ? 'moodMap.useMood' : 'moodMap.playMood'),
          ),
        ),
        if (chosen)
          TextButton(
            key: const ValueKey('clear-mood-target'),
            onPressed: context.read<MoodMapCubit>().clearTarget,
            child: Text(context.tr('moodMap.clearTarget')),
          ),
        if (chosen && nearby.isNotEmpty) ...[
          const SizedBox(height: 12),
          _NearbyTracksPreview(
            tracks: nearby.take(6).toList(growable: false),
            selectedTrackId: state.selectedTrackId,
            onPlay: onPlayTrack,
            onSelect: onSelectTrack,
          ),
        ],
        const SizedBox(height: 10),
        Text(
          context.tr('moodMap.dragHint'),
          style: AppText.bodyXS.copyWith(color: AppColors.textSub),
          textAlign: TextAlign.center,
        ),
      ],
    );
  }
}

class _NearbyTracksPreview extends StatelessWidget {
  const _NearbyTracksPreview({
    required this.tracks,
    required this.selectedTrackId,
    required this.onPlay,
    required this.onSelect,
  });

  final List<MoodMapTrack> tracks;
  final String? selectedTrackId;
  final ValueChanged<MoodMapTrack> onPlay;
  final ValueChanged<MoodMapTrack> onSelect;

  @override
  Widget build(BuildContext context) => Container(
    key: const ValueKey('mood-nearby-preview-list'),
    decoration: BoxDecoration(
      color: AppColors.surface,
      borderRadius: AppRadius.cardBR,
      border: Border.all(color: AppColors.border),
    ),
    padding: const EdgeInsets.fromLTRB(10, 10, 10, 6),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 6),
          child: Text(
            context.tr('moodMap.inThisMood').toUpperCase(),
            style: AppText.label.copyWith(color: AppColors.textSub),
          ),
        ),
        for (final entry in tracks)
          Material(
            color: entry.track.id == selectedTrackId
                ? AppColors.border.withValues(alpha: 0.45)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
            child: InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () => onSelect(entry),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
                child: Row(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: CachedImage(url: entry.track.imageUrl, size: 32),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            entry.track.title,
                            style: AppText.bodyS.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          Text(
                            entry.track.artists.map((a) => a.name).join(', '),
                            style: AppText.bodyXS.copyWith(
                              color: AppColors.textSub,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: context.tr('moodMap.play'),
                      icon: const Icon(Icons.play_arrow_rounded, size: 18),
                      onPressed: () => onPlay(entry),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    ),
  );
}

/// A song's place on the map in plain words, with Play and the personal
/// override. Raw coordinates and model scores are not shown.
class _TrackMoodDetails extends StatelessWidget {
  const _TrackMoodDetails({
    required this.entry,
    required this.onPlay,
    required this.onStartWave,
    required this.onReset,
  });

  final MoodMapTrack entry;
  final VoidCallback onPlay;
  final VoidCallback onStartWave;
  final Future<void> Function()? onReset;

  @override
  Widget build(BuildContext context) {
    final labels = const MoodLabelPolicy().topLabels(
      entry.modelAnalysis.moodDistribution,
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            ClipRRect(
              borderRadius: AppRadius.coverBR,
              child: CachedImage(url: entry.track.imageUrl, size: 52),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    entry.track.title,
                    style: AppText.display3,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    entry.track.artists.map((artist) => artist.name).join(', '),
                    style: AppText.bodyM,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        Text(
          context.tr(
            MoodDescription.keyFor(
              valence: entry.valence,
              arousal: entry.arousal,
            ),
          ),
          key: const ValueKey('mood-track-description'),
          style: AppText.bodyL,
        ),
        if (labels.isNotEmpty) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: labels
                .map(
                  (label) => Chip(
                    label: Text(
                      _moodTag(context, label.key),
                      style: AppText.bodyXS,
                    ),
                  ),
                )
                .toList(growable: false),
          ),
        ],
        const SizedBox(height: 12),
        Text(
          entry.hasPersonalPosition
              ? context.tr('moodMap.placedByYou')
              : context.tr('moodMap.placedByOwlSonic'),
          style: AppText.bodyXS,
        ),
        const SizedBox(height: 16),
        FilledButton.icon(
          key: const ValueKey('mood-track-play'),
          onPressed: onPlay,
          icon: const Icon(Icons.play_arrow_rounded),
          label: Text(context.tr('moodMap.play')),
        ),
        TextButton(
          key: const ValueKey('mood-track-wave'),
          onPressed: onStartWave,
          child: Text(context.tr('moodMap.waveFromTrack')),
        ),
        if (onReset != null)
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              key: const ValueKey('mood-track-reset'),
              onPressed: onReset,
              child: Text(context.tr('moodMap.resetToModel')),
            ),
          ),
        const SizedBox(height: 4),
        Text(context.tr('moodMap.dragHint'), style: AppText.bodyXS),
      ],
    );
  }
}

class _DesktopMoodMapBody extends StatelessWidget {
  const _DesktopMoodMapBody({
    required this.state,
    required this.onPlayMood,
    required this.onEvent,
    this.pickTarget = false,
  });

  final bool pickTarget;
  final MoodMapState state;
  final VoidCallback onPlayMood;
  final ValueChanged<PlayerEvent> onEvent;

  @override
  Widget build(BuildContext context) {
    final selected = state.selectedTrack;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
      child: Row(
        children: [
          Expanded(
            child: Center(
              child: AspectRatio(
                aspectRatio: 1,
                child: _MoodMapCanvas(
                  state: state,
                  onTrackTap: (track) =>
                      context.read<MoodMapCubit>().selectTrack(track.track.id),
                  onTrackLongPress: (track) =>
                      context.read<MoodMapCubit>().selectTrack(track.track.id),
                  onTargetChanged: (target) => context
                      .read<MoodMapCubit>()
                      .setTarget(target.valence, target.arousal),
                ),
              ),
            ),
          ),
          const SizedBox(width: 24),
          SizedBox(
            width: 310,
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _PlayMoodSection(
                    state: state,
                    onPlay: onPlayMood,
                    pickTarget: pickTarget,
                    onPlayTrack: (entry) {
                      final queue = state.nearbyTracks.isEmpty
                          ? [entry.track]
                          : [for (final item in state.nearbyTracks) item.track];
                      onEvent(PlayerQueueSet(queue, startTrack: entry.track));
                    },
                    onSelectTrack: (entry) => context
                        .read<MoodMapCubit>()
                        .selectTrack(entry.track.id),
                  ),
                  if (selected != null) ...[
                    const Divider(height: 32, color: AppColors.border),
                    _TrackMoodDetails(
                      entry: selected,
                      onPlay: () => onEvent(
                        PlayerQueueSet([
                          selected.track,
                        ], startTrack: selected.track),
                      ),
                      onStartWave: () => onEvent(
                        PlayerTrackWaveStarted(track: selected.track),
                      ),
                      onReset: selected.hasPersonalPosition
                          ? () => context
                                .read<MoodMapCubit>()
                                .resetPersonalPosition(selected.track.id)
                          : null,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MoodMapCanvas extends StatefulWidget {
  const _MoodMapCanvas({
    required this.state,
    required this.onTrackTap,
    required this.onTrackLongPress,
    required this.onTargetChanged,
  });

  final MoodMapState state;
  final ValueChanged<MoodMapTrack> onTrackTap;
  final ValueChanged<MoodMapTrack> onTrackLongPress;
  final ValueChanged<MoodPoint> onTargetChanged;

  @override
  State<_MoodMapCanvas> createState() => _MoodMapCanvasState();
}

class _MoodMapCanvasState extends State<_MoodMapCanvas> {
  final _controller = TransformationController();
  final _plotKey = GlobalKey();
  double _scale = 1;
  bool _didInitialAutoFit = false;
  Size _lastCanvasSize = Size.zero;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onTransform);
  }

  void _onTransform() {
    final scale = _controller.value.getMaxScaleOnAxis();
    if ((scale - _scale).abs() < 0.001) return;
    if (mounted) setState(() => _scale = scale);
  }

  @override
  void dispose() {
    _controller.removeListener(_onTransform);
    _controller.dispose();
    super.dispose();
  }

  List<Offset> _trackPoints(Size size) => widget.state.tracks
      .map(
        (entry) => MoodMapGeometry.toCanvas(
          valence: entry.valence,
          arousal: entry.arousal,
          size: size,
        ),
      )
      .toList(growable: false);

  void _maybeAutoFit(Size size) {
    if (_didInitialAutoFit || size.width <= 0 || size.height <= 0) return;
    _didInitialAutoFit = true;
    final points = _trackPoints(size);
    if (!MoodMapViewPolicy.shouldAutoFitOnOpen(points, size)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _controller.value = MoodMapViewPolicy.computeAutoFitMatrix(
        points: points,
        canvasSize: size,
      );
    });
  }

  void _fitToTracks() {
    if (_lastCanvasSize.width <= 0 || _lastCanvasSize.height <= 0) return;
    final points = _trackPoints(_lastCanvasSize);
    if (points.isEmpty) return;
    _controller.value = MoodMapViewPolicy.computeAutoFitMatrix(
      points: points,
      canvasSize: _lastCanvasSize,
    );
  }

  void _resetZoom() {
    _controller.value = Matrix4.identity();
  }

  void _zoomBy(double factor) {
    if (_lastCanvasSize.width <= 0 || _lastCanvasSize.height <= 0) return;
    final currentCenter = _controller.toScene(
      Offset(_lastCanvasSize.width / 2, _lastCanvasSize.height / 2),
    );
    _controller.value = MoodMapViewPolicy.matrixCenteredOn(
      sceneCenter: currentCenter,
      scale: (_scale * factor).clamp(1.0, MoodMapViewPolicy.maxScale),
      canvasSize: _lastCanvasSize,
    );
  }

  void _zoomToPoint(Offset scenePoint, double targetScale) {
    if (_lastCanvasSize.width <= 0 || _lastCanvasSize.height <= 0) return;
    _controller.value = MoodMapViewPolicy.matrixCenteredOn(
      sceneCenter: scenePoint,
      scale: targetScale.clamp(1.0, MoodMapViewPolicy.maxScale),
      canvasSize: _lastCanvasSize,
    );
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = Size(constraints.maxWidth, constraints.maxHeight);
        _lastCanvasSize = size;
        _maybeAutoFit(size);
        return ClipRRect(
          borderRadius: AppRadius.cardBR,
          child: Container(
            decoration: BoxDecoration(
              borderRadius: AppRadius.cardBR,
              border: Border.all(color: AppColors.border),
            ),
            child: Stack(
              fit: StackFit.expand,
              children: [
                InteractiveViewer(
                  transformationController: _controller,
                  minScale: 1,
                  maxScale: MoodMapViewPolicy.maxScale,
                  child: GestureDetector(
                    key: _plotKey,
                    behavior: HitTestBehavior.opaque,
                    onTapUp: (details) =>
                        _handlePlotTap(details.localPosition, size),
                    child: SizedBox(
                      width: size.width,
                      height: size.height,
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          CustomPaint(
                            size: size,
                            painter: _MoodMapPainter(
                              state: widget.state,
                              scale: _scale,
                            ),
                          ),
                          ..._markers(size),
                          if (widget.state.targetValence != null &&
                              widget.state.targetArousal != null)
                            _buildDraggableTargetHandle(size),
                        ],
                      ),
                    ),
                  ),
                ),
                // Axis labels pinned inside safe canvas margins so they never clip.
                IgnorePointer(
                  child: Stack(
                    children: [
                      Align(
                        alignment: Alignment.topCenter,
                        child: Padding(
                          padding: const EdgeInsets.only(top: 10),
                          child: _AxisPill(
                            label: context.tr('moodMap.energetic'),
                          ),
                        ),
                      ),
                      Align(
                        alignment: Alignment.bottomCenter,
                        child: Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: _AxisPill(label: context.tr('moodMap.calm')),
                        ),
                      ),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Padding(
                          padding: const EdgeInsets.only(left: 10),
                          child: _AxisPill(label: context.tr('moodMap.dark')),
                        ),
                      ),
                      Align(
                        alignment: Alignment.centerRight,
                        child: Padding(
                          padding: const EdgeInsets.only(right: 10),
                          child: _AxisPill(label: context.tr('moodMap.bright')),
                        ),
                      ),
                    ],
                  ),
                ),
                // Floating camera controls (Fit / Zoom In / Zoom Out / 1:1).
                Positioned(
                  right: 12,
                  bottom: 12,
                  child: _ZoomControls(
                    scale: _scale,
                    onZoomIn: () => _zoomBy(1.5),
                    onZoomOut: () => _zoomBy(1 / 1.5),
                    onFit: _fitToTracks,
                    onReset: _resetZoom,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildDraggableTargetHandle(Size size) {
    final center = MoodMapGeometry.toCanvas(
      valence: widget.state.targetValence!,
      arousal: widget.state.targetArousal!,
      size: size,
    );
    final handleSize = 36 / _scale;
    return Positioned(
      left: center.dx - handleSize / 2,
      top: center.dy - handleSize / 2,
      child: MouseRegion(
        cursor: SystemMouseCursors.grab,
        child: GestureDetector(
          key: const ValueKey('mood-target-handle'),
          behavior: HitTestBehavior.translucent,
          onPanUpdate: (details) {
            final box =
                _plotKey.currentContext?.findRenderObject() as RenderBox?;
            if (box == null) return;
            final pos = MoodMapGeometry.fromCanvas(
              offset: box.globalToLocal(details.globalPosition),
              size: size,
            );
            widget.onTargetChanged(
              MoodPoint(valence: pos.valence, arousal: pos.arousal),
            );
          },
          child: SizedBox(width: handleSize, height: handleSize),
        ),
      ),
    );
  }

  List<MoodMapTrack> _selectLandmarkEntries(Size size, {int limit = 6}) {
    final candidates = widget.state.tracks
        .where((e) => e.track.imageUrl != null && e.track.imageUrl!.isNotEmpty)
        .toList();
    if (candidates.isEmpty) return const [];
    // Prioritize liked tracks (💎 > 🔥 > ❤️) so familiar favorites anchor the map.
    candidates.sort((a, b) {
      final likeCmp = b.track.likeLevel.value.compareTo(
        a.track.likeLevel.value,
      );
      if (likeCmp != 0) return likeCmp;
      return a.track.id.compareTo(b.track.id);
    });
    final minSepSq = math.pow(math.min(size.width, size.height) * 0.20, 2);
    final chosen = <MoodMapTrack>[];
    final positions = <Offset>[];
    for (final entry in candidates) {
      if (chosen.length >= limit) break;
      final pos = MoodMapGeometry.toCanvas(
        valence: entry.valence,
        arousal: entry.arousal,
        size: size,
      );
      var tooClose = false;
      for (final other in positions) {
        final dx = pos.dx - other.dx;
        final dy = pos.dy - other.dy;
        if (dx * dx + dy * dy < minSepSq) {
          tooClose = true;
          break;
        }
      }
      if (!tooClose) {
        chosen.add(entry);
        positions.add(pos);
      }
    }
    return chosen;
  }

  Iterable<Widget> _markers(Size size) {
    final desktop = AppLayout.isDesktopPlatform;
    final artworkOpacity = desktop
        ? math.max(0.88, MoodMapViewPolicy.artworkOpacity(_scale))
        : MoodMapViewPolicy.artworkOpacity(_scale);
    final showArtwork = artworkOpacity > 0;

    if (!showArtwork) {
      final landmarks = _selectLandmarkEntries(size, limit: 6);
      final selectedEntry = widget.state.tracks
          .where((entry) => entry.track.id == widget.state.selectedTrackId)
          .firstOrNull;
      final shown = <MoodMapTrack>[
        ...landmarks,
        if (selectedEntry != null &&
            landmarks.every((e) => e.track.id != selectedEntry.track.id))
          selectedEntry,
      ];
      return shown.map((entry) {
        final center = MoodMapGeometry.toCanvas(
          valence: entry.valence,
          arousal: entry.arousal,
          size: size,
        );
        final isSelected = entry.track.id == widget.state.selectedTrackId;
        final markerSize = (isSelected ? 28.0 : 24.0) / _scale;
        final accent = _quadrantColor(entry.valence, entry.arousal);
        final artists = entry.track.artists.map((a) => a.name).join(', ');
        final tooltip = artists.isEmpty
            ? entry.track.title
            : '${entry.track.title} — $artists';
        return Positioned(
          left: center.dx - markerSize / 2,
          top: center.dy - markerSize / 2,
          child: GestureDetector(
            key: ValueKey('mood-map-track-${entry.track.id}'),
            onTap: () => widget.onTrackTap(entry),
            child: Tooltip(
              message: tooltip,
              child: Container(
                width: markerSize,
                height: markerSize,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: AppColors.surface,
                  border: Border.all(
                    color: isSelected
                        ? AppColors.text
                        : accent.withValues(alpha: 0.85),
                    width: (isSelected ? 2.2 : 1.5) / _scale,
                  ),
                ),
                clipBehavior: Clip.antiAlias,
                child: CachedImage(
                  url: entry.track.imageUrl,
                  size: markerSize,
                  fallback: Icon(
                    Icons.music_note_rounded,
                    size: 13 / _scale,
                    color: AppColors.textSub,
                  ),
                ),
              ),
            ),
          ),
        );
      });
    }

    final insideIds = widget.state.tracksInsideRadius;
    final clusters = _visibleClusteredEntries(size, insideIds);
    final screenDiameter = _scale >= 3.0
        ? MoodMapViewPolicy.artworkMarkerScreenSize
        : MoodMapViewPolicy.compactArtworkScreenSize;
    final markerSize = screenDiameter / _scale;

    return clusters.map((cluster) {
      final entry = cluster.primary;
      final center = cluster.position;
      final isSelected = entry.track.id == widget.state.selectedTrackId;
      final hasTarget =
          widget.state.targetValence != null &&
          widget.state.targetArousal != null;
      final isInside = !hasTarget || insideIds.contains(entry.track.id);
      final artists = entry.track.artists.map((a) => a.name).join(', ');
      final tooltip = artists.isEmpty
          ? entry.track.title
          : '${entry.track.title} — $artists';
      final accent = _quadrantColor(entry.valence, entry.arousal);

      return Positioned(
        left: center.dx - markerSize / 2,
        top: center.dy - markerSize / 2,
        child: GestureDetector(
          key: ValueKey('mood-map-track-${entry.track.id}'),
          onTap: () {
            if (cluster.hiddenCount > 0 && _scale < 5.5) {
              _zoomToPoint(center, _scale * 1.75);
            }
            widget.onTrackTap(entry);
          },
          onLongPress: () => widget.onTrackLongPress(entry),
          onPanUpdate: (details) => _drag(entry, details.globalPosition, size),
          onPanEnd: (_) {
            final cubit = context.read<MoodMapCubit>();
            final current = cubit.state.tracks
                .where((candidate) => candidate.track.id == entry.track.id)
                .firstOrNull;
            if (current == null) return;
            cubit.savePersonalPosition(
              current.track.id,
              current.valence,
              current.arousal,
            );
          },
          child: Tooltip(
            message: tooltip,
            child: Opacity(
              opacity: isSelected
                  ? 1.0
                  : isInside
                  ? artworkOpacity
                  : (artworkOpacity * 0.42),
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  Container(
                    width: markerSize,
                    height: markerSize,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: AppColors.surface,
                      border: Border.all(
                        color: isSelected
                            ? AppColors.text
                            : isInside
                            ? accent.withValues(alpha: 0.85)
                            : AppColors.bg,
                        width: (isSelected ? 2.6 : 1.6) / _scale,
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.45),
                          blurRadius: 6 / _scale,
                        ),
                      ],
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: CachedImage(
                      url: entry.track.imageUrl,
                      size: markerSize,
                      fallback: Icon(
                        Icons.music_note_rounded,
                        size: 16 / _scale,
                        color: AppColors.textSub,
                      ),
                    ),
                  ),
                  if (cluster.hiddenCount > 0)
                    Positioned(
                      right: -4 / _scale,
                      bottom: -3 / _scale,
                      child: Container(
                        padding: EdgeInsets.symmetric(
                          horizontal: 4.5 / _scale,
                          vertical: 1.5 / _scale,
                        ),
                        decoration: BoxDecoration(
                          color: AppColors.bg.withValues(alpha: 0.92),
                          borderRadius: BorderRadius.circular(10 / _scale),
                          border: Border.all(
                            color: AppColors.borderAct,
                            width: 1 / _scale,
                          ),
                        ),
                        child: Text(
                          '+${cluster.hiddenCount}',
                          style: TextStyle(
                            color: AppColors.text,
                            fontSize: 9.5 / _scale,
                            fontWeight: FontWeight.w700,
                            height: 1.1,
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
    });
  }

  List<ClusteredMarker<MoodMapTrack>> _visibleClusteredEntries(
    Size size,
    Set<String> insideIds,
  ) {
    final viewport = Rect.fromPoints(
      _controller.toScene(Offset.zero),
      _controller.toScene(Offset(size.width, size.height)),
    ).inflate(MoodMapViewPolicy.artworkMarkerScreenSize / _scale);
    return MoodMapViewPolicy.selectSpacedVisible(
      entries: widget.state.tracks,
      viewport: viewport,
      positionOf: (entry) => MoodMapGeometry.toCanvas(
        valence: entry.valence,
        arousal: entry.arousal,
        size: size,
      ),
      isPrioritized: (entry) =>
          entry.track.id == widget.state.selectedTrackId ||
          insideIds.contains(entry.track.id),
      minSceneSpacing: MoodMapViewPolicy.minArtworkScreenSpacing / _scale,
    );
  }

  void _drag(MoodMapTrack entry, Offset globalPosition, Size size) {
    final box = _plotKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null) return;
    final position = MoodMapGeometry.fromCanvas(
      offset: box.globalToLocal(globalPosition),
      size: size,
    );
    context.read<MoodMapCubit>().previewPersonalPosition(
      entry.track.id,
      position.valence,
      position.arousal,
    );
  }

  void _handlePlotTap(Offset offset, Size size) {
    final target = MoodMapGeometry.fromCanvas(offset: offset, size: size);
    widget.onTargetChanged(
      MoodPoint(valence: target.valence, arousal: target.arousal),
    );
  }
}

class _AxisPill extends StatelessWidget {
  const _AxisPill({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
    decoration: BoxDecoration(
      color: AppColors.bg.withValues(alpha: 0.72),
      borderRadius: BorderRadius.circular(20),
      border: Border.all(color: AppColors.border.withValues(alpha: 0.6)),
    ),
    child: Text(
      label,
      style: AppText.bodyXS.copyWith(
        color: AppColors.textSub,
        fontWeight: FontWeight.w600,
        letterSpacing: 0.3,
      ),
    ),
  );
}

class _ZoomControls extends StatelessWidget {
  const _ZoomControls({
    required this.scale,
    required this.onZoomIn,
    required this.onZoomOut,
    required this.onFit,
    required this.onReset,
  });

  final double scale;
  final VoidCallback onZoomIn;
  final VoidCallback onZoomOut;
  final VoidCallback onFit;
  final VoidCallback onReset;

  @override
  Widget build(BuildContext context) => Container(
    decoration: BoxDecoration(
      color: AppColors.bg.withValues(alpha: 0.82),
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: AppColors.border),
    ),
    padding: const EdgeInsets.all(4),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _ZoomButton(
          key: const ValueKey('mood-map-fit'),
          tooltip: context.tr('moodMap.fitToTracks'),
          icon: Icons.center_focus_strong_rounded,
          onPressed: onFit,
        ),
        _ZoomButton(
          key: const ValueKey('mood-map-zoom-out'),
          tooltip: context.tr('moodMap.zoomOut'),
          icon: Icons.remove_rounded,
          onPressed: scale > 1.02 ? onZoomOut : null,
        ),
        _ZoomButton(
          key: const ValueKey('mood-map-zoom-in'),
          tooltip: context.tr('moodMap.zoomIn'),
          icon: Icons.add_rounded,
          onPressed: scale < MoodMapViewPolicy.maxScale - 0.05
              ? onZoomIn
              : null,
        ),
        if (scale > 1.05)
          _ZoomButton(
            key: const ValueKey('mood-map-reset-zoom'),
            tooltip: context.tr('moodMap.resetZoom'),
            icon: Icons.fit_screen_rounded,
            onPressed: onReset,
          ),
      ],
    ),
  );
}

class _ZoomButton extends StatelessWidget {
  const _ZoomButton({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.onPressed,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: tooltip,
    child: InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onPressed,
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: Icon(
          icon,
          size: 18,
          color: onPressed != null
              ? AppColors.text
              : AppColors.muted.withValues(alpha: 0.4),
        ),
      ),
    ),
  );
}

class _MoodMapPainter extends CustomPainter {
  const _MoodMapPainter({required this.state, required this.scale});

  final MoodMapState state;
  final double scale;

  static ui.Picture? _cachedBackdrop;
  static Size? _cachedBackdropSize;
  static List<MoodMapTrack>? _cachedBackdropTracks;

  static ui.Picture _getOrRecordBackdrop(
    Size size,
    List<MoodMapTrack> tracks,
  ) {
    if (_cachedBackdrop != null &&
        _cachedBackdropSize == size &&
        identical(_cachedBackdropTracks, tracks)) {
      return _cachedBackdrop!;
    }
    _cachedBackdrop?.dispose();
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder, Offset.zero & size);
    final bounds = Offset.zero & size;
    canvas.drawRect(bounds, Paint()..color = const Color(0xFF121419));
    _paintCornerGlowStatic(
      canvas,
      bounds,
      const Alignment(-0.85, -0.85),
      const Color(0xFF3A1D29),
    );
    _paintCornerGlowStatic(
      canvas,
      bounds,
      const Alignment(0.85, -0.85),
      const Color(0xFF382C18),
    );
    _paintCornerGlowStatic(
      canvas,
      bounds,
      const Alignment(-0.85, 0.85),
      const Color(0xFF1A223B),
    );
    _paintCornerGlowStatic(
      canvas,
      bounds,
      const Alignment(0.85, 0.85),
      const Color(0xFF16332B),
    );
    if (tracks.length >= 20) {
      _paintSmoothDensityStatic(canvas, size, tracks);
    }
    final picture = recorder.endRecording();
    _cachedBackdrop = picture;
    _cachedBackdropSize = size;
    _cachedBackdropTracks = tracks;
    return picture;
  }

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawPicture(_getOrRecordBackdrop(size, state.tracks));

    // Subtle concentric rings + axes.
    final ringPaint = Paint()
      ..color = AppColors.borderAct.withValues(alpha: 0.28)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1 / scale;
    final center = Offset(size.width / 2, size.height / 2);
    final minDim = math.min(size.width, size.height);
    canvas.drawCircle(center, minDim * 0.22, ringPaint);
    canvas.drawCircle(center, minDim * 0.42, ringPaint);

    final axisPaint = Paint()
      ..color = AppColors.borderAct.withValues(alpha: 0.48)
      ..strokeWidth = 1 / scale;
    canvas.drawLine(
      Offset(size.width / 2, 0),
      Offset(size.width / 2, size.height),
      axisPaint,
    );
    canvas.drawLine(
      Offset(0, size.height / 2),
      Offset(size.width, size.height / 2),
      axisPaint,
    );

    final targetV = state.targetValence;
    final targetA = state.targetArousal;
    final hasTarget = targetV != null && targetA != null;
    final insideIds = hasTarget ? state.tracksInsideRadius : const <String>{};

    // Draw crisp individual track dots for every track so the true shape of
    // the library is always legible, highlighting tracks inside the reach zone.
    for (final entry in state.tracks) {
      final point = MoodMapGeometry.toCanvas(
        valence: entry.valence,
        arousal: entry.arousal,
        size: size,
      );
      final tint = _quadrantColor(entry.valence, entry.arousal);
      final inside = !hasTarget || insideIds.contains(entry.track.id);
      final dotRadius = (inside ? 3.0 : 2.2) / scale;
      final dotColor = inside
          ? tint.withValues(alpha: hasTarget ? 0.95 : 0.82)
          : tint.withValues(alpha: 0.22);
      canvas.drawCircle(point, dotRadius, Paint()..color = dotColor);
    }

    // Soft radial mood glow + point crosshair on top.
    if (hasTarget) {
      final targetCenter = MoodMapGeometry.toCanvas(
        valence: targetV,
        arousal: targetA,
        size: size,
      );
      final glowRadius = (state.radius * size.width / 2).clamp(
        26.0 / scale,
        size.width * 0.28,
      );
      final accent = _quadrantColor(targetV, targetA);
      canvas.drawCircle(
        targetCenter,
        glowRadius,
        Paint()
          ..shader = RadialGradient(
            colors: [
              accent.withValues(alpha: 0.28),
              accent.withValues(alpha: 0.08),
              accent.withValues(alpha: 0.0),
            ],
            stops: const [0.0, 0.55, 1.0],
          ).createShader(
            Rect.fromCircle(center: targetCenter, radius: glowRadius),
          ),
      );
      final cross = Paint()
        ..color = AppColors.text
        ..strokeWidth = 1.5 / scale;
      canvas.drawCircle(
        targetCenter,
        10 / scale,
        Paint()
          ..color = AppColors.bg.withValues(alpha: 0.7)
          ..style = PaintingStyle.fill,
      );
      canvas.drawCircle(
        targetCenter,
        10 / scale,
        Paint()
          ..color = AppColors.text
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.8 / scale,
      );
      canvas.drawLine(
        targetCenter.translate(-15 / scale, 0),
        targetCenter.translate(-6 / scale, 0),
        cross,
      );
      canvas.drawLine(
        targetCenter.translate(6 / scale, 0),
        targetCenter.translate(15 / scale, 0),
        cross,
      );
      canvas.drawLine(
        targetCenter.translate(0, -15 / scale),
        targetCenter.translate(0, -6 / scale),
        cross,
      );
      canvas.drawLine(
        targetCenter.translate(0, 6 / scale),
        targetCenter.translate(0, 15 / scale),
        cross,
      );
      canvas.drawCircle(
        targetCenter,
        2.4 / scale,
        Paint()..color = AppColors.text,
      );
    }
  }

  static void _paintCornerGlowStatic(
    Canvas canvas,
    Rect bounds,
    Alignment center,
    Color color,
  ) {
    final paint = Paint()
      ..shader = RadialGradient(
        center: center,
        radius: 1.05,
        colors: [color.withValues(alpha: 0.55), color.withValues(alpha: 0.0)],
      ).createShader(bounds);
    canvas.drawRect(bounds, paint);
  }

  static void _paintSmoothDensityStatic(
    Canvas canvas,
    Size size,
    List<MoodMapTrack> tracks,
  ) {
    const cells = 28;
    final bins = List<int>.filled(cells * cells, 0);
    for (final entry in tracks) {
      final x = (((entry.valence + 1) / 2) * cells).floor().clamp(0, cells - 1);
      final y = (((1 - entry.arousal) / 2) * cells).floor().clamp(0, cells - 1);
      bins[y * cells + x]++;
    }
    var maxCount = 0;
    for (final c in bins) {
      if (c > maxCount) maxCount = c;
    }
    if (maxCount <= 0) return;

    final cellW = size.width / cells;
    final cellH = size.height / cells;
    final blurSigma = math.max(cellW, cellH) * 1.15;
    final paint = Paint()
      ..maskFilter = MaskFilter.blur(BlurStyle.normal, blurSigma);

    for (var i = 0; i < bins.length; i++) {
      final count = bins[i];
      if (count == 0) continue;
      final gx = i % cells;
      final gy = i ~/ cells;
      final v = ((gx + 0.5) / cells) * 2 - 1;
      final a = 1 - ((gy + 0.5) / cells) * 2;
      final norm = math.sqrt(count / maxCount);
      final tint = _quadrantColor(v, a);
      paint.color = tint.withValues(alpha: 0.06 + 0.22 * norm);
      canvas.drawCircle(
        Offset((gx + 0.5) * cellW, (gy + 0.5) * cellH),
        math.max(cellW, cellH) * (1.1 + 0.6 * norm),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _MoodMapPainter oldDelegate) =>
      oldDelegate.state != state || oldDelegate.scale != scale;
}
