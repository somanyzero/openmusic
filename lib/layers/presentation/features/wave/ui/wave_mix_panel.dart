import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/services/recommendation/wave_feedback_store.dart';
import 'package:owlsonic/core/services/recommendation/wave_mix.dart';
import 'package:owlsonic/core/services/recommendation/wave_mix_settings.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/core/utils/locale_keys_v2.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/features/wave/ui/similar_songs_sheet.dart';
import 'package:owlsonic/layers/presentation/shared/playback/shared_save_button.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/app_surface.dart';

/// Wave 2.0 controls under the Wave card: where it plays from (MY LIBRARY /
/// BALANCED / DISCOVER), what is playing and coming up, and feedback. The mode
/// is read when a Wave starts and when it asks for more songs; the Wave's own
/// engines and preferences are not touched here.
class WaveMixPanel extends StatelessWidget {
  const WaveMixPanel({super.key});

  @override
  Widget build(BuildContext context) {
    if (!getIt.isRegistered<WaveMixSettings>() ||
        !getIt.isRegistered<WaveFeedbackStore>()) {
      return const SizedBox.shrink();
    }
    return WaveMixView(
      settings: getIt<WaveMixSettings>().mode,
      onMode: getIt<WaveMixSettings>().set,
      feedback: getIt<WaveFeedbackStore>(),
    );
  }
}

class WaveMixView extends StatelessWidget {
  const WaveMixView({
    super.key,
    required this.settings,
    required this.onMode,
    required this.feedback,
  });

  final ValueListenable<WaveMixMode> settings;
  final Future<void> Function(WaveMixMode mode) onMode;
  final WaveFeedbackStore feedback;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      ValueListenableBuilder<WaveMixMode>(
        valueListenable: settings,
        builder: (context, mode, _) =>
            _ModeSelector(mode: mode, onMode: onMode),
      ),
      BlocBuilder<PlayerBloc, PlayerState>(
        buildWhen: (a, b) =>
            a.waveSession != b.waveSession ||
            a.queue != b.queue ||
            a.currentIndex != b.currentIndex,
        builder: (context, state) {
          if (state.waveSession == null || state.queue.isEmpty) {
            return const SizedBox.shrink();
          }
          return _Session(state: state, feedback: feedback);
        },
      ),
    ],
  );
}

String _modeLabel(WaveMixMode m) => switch (m) {
  WaveMixMode.myLibrary => LocaleKeysV2.waveModeMyLibrary,
  WaveMixMode.balanced => LocaleKeysV2.waveModeBalanced,
  WaveMixMode.discover => LocaleKeysV2.waveModeDiscover,
};

String _modeHint(WaveMixMode m) => switch (m) {
  WaveMixMode.myLibrary => LocaleKeysV2.waveModeMyLibraryHint,
  WaveMixMode.balanced => LocaleKeysV2.waveModeBalancedHint,
  WaveMixMode.discover => LocaleKeysV2.waveModeDiscoverHint,
};

class _ModeSelector extends StatelessWidget {
  const _ModeSelector({required this.mode, required this.onMode});

  final WaveMixMode mode;
  final Future<void> Function(WaveMixMode) onMode;

  @override
  Widget build(BuildContext context) {
    final segmented = SegmentedButton<WaveMixMode>(
      key: const ValueKey('wave-mix-modes'),
      segments: [
        for (final m in WaveMixMode.values)
          ButtonSegment(
            value: m,
            label: Text(
              context.tr(_modeLabel(m)),
              key: ValueKey('wave-mode-${m.name}'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
      selected: {mode},
      showSelectedIcon: false,
      onSelectionChanged: (s) => onMode(s.single),
      style: ButtonStyle(
        visualDensity: VisualDensity.compact,
        foregroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? AppColors.text
              : AppColors.muted,
        ),
        backgroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? AppColors.surface2
              : Colors.transparent,
        ),
        side: WidgetStateProperty.all(
          const BorderSide(color: AppColors.border),
        ),
        textStyle: WidgetStateProperty.all(AppText.bodyS),
      ),
    );

    final hint = Text(
      context.tr(_modeHint(mode)),
      key: const ValueKey('wave-mode-hint'),
      style: AppText.bodyM.copyWith(fontSize: 12, color: AppColors.textSub),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 640;
        if (wide) {
          return Padding(
            key: const ValueKey('wave-mix'),
            padding: const EdgeInsets.only(top: 14),
            child: Row(
              children: [
                Text(
                  context.tr(LocaleKeysV2.waveMixTitle).toUpperCase(),
                  style: AppText.label.copyWith(color: AppColors.textSub),
                ),
                const SizedBox(width: 14),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 380),
                  child: segmented,
                ),
                const SizedBox(width: 14),
                Expanded(child: hint),
              ],
            ),
          );
        }
        return Column(
          key: const ValueKey('wave-mix'),
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 16, bottom: 8),
              child: Text(
                context.tr(LocaleKeysV2.waveMixTitle).toUpperCase(),
                style: AppText.label,
              ),
            ),
            SizedBox(width: double.infinity, child: segmented),
            const SizedBox(height: 6),
            hint,
          ],
        );
      },
    );
  }
}

bool _isUnsaved(Track t) => t.isSharedPlayable;

class _Session extends StatelessWidget {
  const _Session({required this.state, required this.feedback});

  final PlayerState state;
  final WaveFeedbackStore feedback;

  void _dontRecommend(BuildContext context, int index) {
    if (index < 0 ||
        index >= state.queue.length ||
        index >= state.queueItemIds.length) {
      return;
    }
    final track = state.queue[index];
    final bloc = context.read<PlayerBloc>();
    final messenger = ScaffoldMessenger.of(context);
    final undoLabel = context.tr(LocaleKeysV2.waveUndo);
    final done = context.tr(LocaleKeysV2.waveDontRecommendDone);
    feedback.block(track.id);
    bloc.add(PlayerQueueItemRemoved(state.queueItemIds[index]));
    messenger
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(
          content: Text(done),
          action: SnackBarAction(
            label: undoLabel,
            onPressed: () => feedback.unblock(track.id),
          ),
        ),
      );
  }

  void _playNext(BuildContext context, int index) {
    final bloc = context.read<PlayerBloc>();
    final target = state.currentIndex + 1;
    if (index == target) return;
    bloc.add(PlayerQueueItemMoved(from: index, to: target));
  }

  @override
  Widget build(BuildContext context) {
    final current =
        state.queue[state.currentIndex.clamp(0, state.queue.length - 1)];
    final upcoming = <int>[
      for (
        var i = state.currentIndex + 1;
        i < state.queue.length && i <= state.currentIndex + 3;
        i++
      )
        i,
    ];
    return Column(
      key: const ValueKey('wave-session-panel'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 20, bottom: 8),
          child: Text(
            context.tr(LocaleKeysV2.waveNowTitle).toUpperCase(),
            style: AppText.label,
          ),
        ),
        AppSurface(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                current.title,
                key: const ValueKey('wave-now-title'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: AppText.bodyL,
              ),
              Text(
                current.artists.map((a) => a.name).join(', '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppText.bodyM.copyWith(fontSize: 12),
              ),
              const SizedBox(height: 4),
              _OriginBadge(unsaved: _isUnsaved(current), id: current.id),
              const SizedBox(height: 8),
              Wrap(
                spacing: 4,
                runSpacing: 0,
                children: [
                  TextButton.icon(
                    key: const ValueKey('wave-skip'),
                    onPressed: () =>
                        context.read<PlayerBloc>().add(PlayerSkippedNext()),
                    icon: const Icon(Icons.skip_next_rounded, size: 18),
                    label: Text(context.tr(LocaleKeysV2.waveSkip)),
                  ),
                  TextButton.icon(
                    key: const ValueKey('wave-more-like-this'),
                    onPressed: () {
                      final asset = current.sharedAssetRef;
                      if (asset != null) {
                        if (getIt.isRegistered<OwlSonic2Api>()) {
                          unawaited(
                            getIt<OwlSonic2Api>()
                                .putWaveFeedback(
                                  asset.assetId,
                                  WaveFeedbackSignal.moreLikeThis,
                                )
                                .catchError(
                                  (_) => WaveFeedbackResult(
                                    assetId: asset.assetId,
                                    signal: WaveFeedbackSignal.moreLikeThis,
                                    updatedAt: DateTime.now().toUtc(),
                                  ),
                                ),
                          );
                        }
                        // A shared song is seeded by the server.
                        showSimilarSongsSheet(
                          context,
                          seedAssetId: asset.assetId,
                        );
                      } else if (!_isUnsaved(current)) {
                        context.read<PlayerBloc>().add(
                          PlayerTrackWaveStarted(track: current),
                        );
                      }
                    },
                    icon: const Icon(Icons.auto_awesome_rounded, size: 18),
                    label: Text(context.tr(LocaleKeysV2.waveMoreLikeThis)),
                  ),
                  TextButton.icon(
                    key: const ValueKey('wave-dont-recommend'),
                    onPressed: () =>
                        _dontRecommend(context, state.currentIndex),
                    icon: const Icon(Icons.block_rounded, size: 18),
                    label: Text(context.tr(LocaleKeysV2.waveDontRecommend)),
                  ),
                ],
              ),
              if (current.sharedAssetRef case final asset?)
                Align(
                  alignment: Alignment.centerLeft,
                  child: SharedSaveButton(assetId: asset.assetId),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(top: 16, bottom: 4),
          child: Text(
            context.tr(LocaleKeysV2.waveUpNextTitle).toUpperCase(),
            style: AppText.label,
          ),
        ),
        if (upcoming.isEmpty)
          Text(
            context.tr(LocaleKeysV2.waveEmptyUpNext),
            key: const ValueKey('wave-up-next-empty'),
            style: AppText.bodyM.copyWith(fontSize: 12),
          ),
        for (final i in upcoming)
          _UpNextRow(
            key: ValueKey('wave-up-${state.queueItemIds[i]}'),
            track: state.queue[i],
            isNext: i == state.currentIndex + 1,
            onPlayNext: () => _playNext(context, i),
            onDontRecommend: () => _dontRecommend(context, i),
          ),
      ],
    );
  }
}

class _OriginBadge extends StatelessWidget {
  const _OriginBadge({required this.unsaved, required this.id});

  final bool unsaved;
  final String id;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Icon(
        unsaved ? Icons.cloud_queue_rounded : Icons.library_music_rounded,
        size: 14,
        color: AppColors.muted,
      ),
      const SizedBox(width: 6),
      Flexible(
        child: Text(
          context.tr(
            unsaved
                ? LocaleKeysV2.waveOriginNew
                : LocaleKeysV2.waveOriginLibrary,
          ),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          key: ValueKey('wave-origin-${unsaved ? 'new' : 'library'}'),
          style: AppText.bodyM.copyWith(fontSize: 11, color: AppColors.muted),
        ),
      ),
    ],
  );
}

class _UpNextRow extends StatelessWidget {
  const _UpNextRow({
    super.key,
    required this.track,
    required this.isNext,
    required this.onPlayNext,
    required this.onDontRecommend,
  });

  final Track track;
  final bool isNext;
  final VoidCallback onPlayNext;
  final VoidCallback onDontRecommend;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                track.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppText.bodyL.copyWith(fontSize: 13),
              ),
              _OriginBadge(unsaved: _isUnsaved(track), id: track.id),
            ],
          ),
        ),
        if (!isNext)
          IconButton(
            key: ValueKey('wave-play-next-${track.id}'),
            tooltip: context.tr(LocaleKeysV2.wavePlayNext),
            onPressed: onPlayNext,
            icon: const Icon(Icons.playlist_play_rounded, size: 22),
          ),
        IconButton(
          key: ValueKey('wave-block-${track.id}'),
          tooltip: context.tr(LocaleKeysV2.waveDontRecommend),
          onPressed: onDontRecommend,
          icon: const Icon(Icons.block_rounded, size: 20),
        ),
      ],
    ),
  );
}
