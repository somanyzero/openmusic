import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/core/layout/app_layout.dart';
import 'package:owlsonic/layers/presentation/features/library/ui/library_screen.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/desktop_state_view.dart';
import 'package:owlsonic/layers/presentation/features/history/bloc/history/history_bloc.dart';
import 'package:owlsonic/layers/presentation/features/statistic/bloc/statistic/statistic_bloc.dart';
import 'package:owlsonic/layers/domain/entities/statistic.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/features/track/ui/widgets/track_item.dart';
import 'package:owlsonic/layers/presentation/shared/models/ui_error_localization.dart';

class HistoryScreen extends StatelessWidget {
  const HistoryScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final desktop = AppLayout.isDesktopPlatform;
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        backgroundColor: AppColors.bg,
        automaticallyImplyLeading: !desktop,
        title: Text(
          context.tr('home.historySidebar'),
          style: desktop ? AppText.display2 : AppText.display3,
        ),
      ),
      body: Column(
        children: [
          if (AppLayout.isDesktopPlatform)
            Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: AppLayout.wideContentWidth,
                ),
                child: const SizedBox(
                  width: double.infinity,
                  child: _StatisticsSummary(),
                ),
              ),
            )
          else
            const SizedBox(width: double.infinity, child: _StatisticsSummary()),
          Expanded(
            child: BlocBuilder<HistoryBloc, HistoryState>(
              builder: (context, state) {
                if (state is HistoryError) {
                  if (AppLayout.isDesktopPlatform)
                    return DesktopStateView(
                      icon: Icons.error_outline,
                      title: state.error.localized(context),
                      actionLabel: context.tr('common.retry'),
                      onAction: () => context.read<HistoryBloc>().add(
                        const RefreshHistoryEvent(),
                      ),
                    );
                  return Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            state.error.localized(context),
                            textAlign: TextAlign.center,
                            style: AppText.bodyM,
                          ),
                          const SizedBox(height: 12),
                          TextButton(
                            onPressed: () => context.read<HistoryBloc>().add(
                              const RefreshHistoryEvent(),
                            ),
                            child: Text(context.tr('common.retry')),
                          ),
                        ],
                      ),
                    ),
                  );
                }
                if (state is! HistoryLoaded) {
                  if (AppLayout.isDesktopPlatform)
                    return DesktopStateView(
                      icon: Icons.history,
                      title: context.tr('common.loading'),
                      loading: true,
                    );
                  return const Center(child: CircularProgressIndicator());
                }
                if (state.tracks.isEmpty) {
                  if (AppLayout.isDesktopPlatform)
                    return DesktopStateView(
                      icon: Icons.history,
                      title: context.tr('home.historySidebar'),
                      detail: context.tr('home.historyEmpty'),
                    );
                  return Center(child: Text(context.tr('home.historyEmpty')));
                }
                if (AppLayout.isDesktopPlatform) {
                  return Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        maxWidth: AppLayout.wideContentWidth,
                      ),
                      child: DesktopLibraryTrackTable(tracks: state.tracks),
                    ),
                  );
                }
                return _MobileHistoryTrackList(tracks: state.tracks);
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _MobileHistoryTrackList extends StatelessWidget {
  const _MobileHistoryTrackList({required this.tracks});

  final List<Track> tracks;

  @override
  Widget build(BuildContext context) {
    final playerBloc = context.read<PlayerBloc?>();
    if (playerBloc == null) {
      return _buildList(context, currentTrackId: null, isPlaying: false);
    }
    return BlocSelector<
      PlayerBloc,
      PlayerState,
      ({String? currentTrackId, bool isPlaying})
    >(
      bloc: playerBloc,
      selector: (s) =>
          (currentTrackId: s.currentTrack?.id, isPlaying: s.isPlaying),
      builder: (context, sel) => _buildList(
        context,
        currentTrackId: sel.currentTrackId,
        isPlaying: sel.isPlaying,
      ),
    );
  }

  Widget _buildList(
    BuildContext context, {
    required String? currentTrackId,
    required bool isPlaying,
  }) {
    final playable = [
      for (final t in tracks)
        if (t.isReadyToPlay && t.source.isAvailable) t,
    ];
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(24, 12, 24, 24),
      itemCount: tracks.length,
      itemBuilder: (context, index) {
        final track = tracks[index];
        final available = track.isReadyToPlay && track.source.isAvailable;
        final isCurrent = currentTrackId == track.id;
        return TrackItem(
          track: track,
          isPlaying: isCurrent && isPlaying,
          isCurrent: isCurrent,
          isAvailable: available,
          onTap: () {
            if (!available) return;
            context.read<PlayerBloc>().add(
              PlayerQueueSet(playable, startTrack: track),
            );
          },
        );
      },
    );
  }
}

class _StatisticsSummary extends StatelessWidget {
  const _StatisticsSummary();

  @override
  Widget build(
    BuildContext context,
  ) => BlocBuilder<StatisticBloc, StatisticState>(
    builder: (context, state) {
      final selected = switch (state) {
        StatisticsLoaded(:final statistics) => statistics.period,
        StatisticsLoading(:final period) => period,
        _ => StatsPeriod.twoWeeks,
      };
      return Padding(
        padding: const EdgeInsets.fromLTRB(24, 8, 24, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            DropdownButton<StatsPeriod>(
              key: const ValueKey('statistics-period'),
              value: selected,
              items: [
                for (final period in StatsPeriod.values)
                  DropdownMenuItem(
                    value: period,
                    child: Text(context.tr('statistics.period.${period.name}')),
                  ),
              ],
              onChanged: (period) {
                if (period != null) {
                  context.read<StatisticBloc>().add(ChangePeriodEvent(period));
                }
              },
            ),
            if (state is StatisticsLoaded)
              Text(
                context.tr(
                  'statistics.summary',
                  namedArgs: {
                    'tracks': '${state.statistics.totalTracks}',
                    'artists': '${state.statistics.uniqueArtists}',
                    'minutes':
                        '${state.statistics.totalTracks > 0 && state.statistics.totalTime > Duration.zero && state.statistics.totalTime.inMinutes == 0 ? 1 : state.statistics.totalTime.inMinutes}',
                  },
                ),
                key: const ValueKey('statistics-summary'),
                style: AppText.bodyM,
              )
            else if (state is StatisticsError)
              Text(state.error.localized(context), style: AppText.bodyM),
            if (state is StatisticsLoaded &&
                state.statistics.bySource.isNotEmpty)
              Wrap(
                key: const ValueKey('statistics-sources'),
                spacing: 12,
                children: [
                  for (final entry in state.statistics.bySource.entries)
                    Text(
                      '${_sourceName(context, entry.key)}: ${entry.value}',
                      style: AppText.bodyS,
                    ),
                ],
              ),
          ],
        ),
      );
    },
  );

  static String _sourceName(BuildContext context, SourceType source) =>
      switch (source) {
        SourceType.localFile => context.tr('library.filterLocal'),
        SourceType.soundcloud => 'SoundCloud',
        SourceType.youtube => 'YouTube',
        SourceType.spotify => 'Spotify',
        SourceType.owlsonic => 'OwlSonic',
        SourceType.unknown => context.tr('statistics.otherSource'),
      };
}
