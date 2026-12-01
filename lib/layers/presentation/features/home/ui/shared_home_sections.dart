import 'package:owlsonic/layers/presentation/shared/playback/shared_save_button.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:owlsonic/core/services/cloud/server_capabilities_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/core/utils/locale_keys_v2.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_artwork.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/repositories/owlsonic2_ports.dart';
import 'package:owlsonic/layers/presentation/features/home/bloc/home_feed_cubit.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/features/track/bloc/track/track_bloc.dart';
import 'package:owlsonic/layers/presentation/shared/playback/shared_play.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/app_surface.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/cached_image.dart';

/// Server Home sections (continue listening, recent Library, new shared
/// audio) on top of the local Home. Real sections only: a section the server
/// reports empty is hidden, a degraded one says so, and `recommended` /
/// `popular` (empty by design today) are never filled in here.
class SharedHomeSections extends StatelessWidget {
  const SharedHomeSections({
    super.key,
    this.excludeSections = const {},
    this.horizontalPadding = 24,
  });

  final Set<HomeSectionId> excludeSections;
  final double horizontalPadding;

  @override
  Widget build(BuildContext context) => !getIt.isRegistered<HomeFeedCubit>()
      ? const SizedBox.shrink()
      : BlocProvider(
          create: (_) => getIt<HomeFeedCubit>()..load(),
          child: HomeFeedReload(
            scope: getIt<AccountScope>(),
            capabilities: getIt.isRegistered<ServerCapabilitiesService>()
                ? getIt<ServerCapabilitiesService>().state
                : null,
            child: HomeFeedSections(
              onPlay: (item) => _playItem(context, item),
              excludeSections: excludeSections,
              horizontalPadding: horizontalPadding,
            ),
          ),
        );
}

/// Loads the feed again when a confirmed account appears (sign-in, another
/// account). The cubit itself only clears on a change, so a feed someone is
/// looking at never shows the previous account's sections.
class HomeFeedReload extends StatefulWidget {
  const HomeFeedReload({
    super.key,
    required this.scope,
    required this.child,
    this.capabilities,
  });

  final AccountScope scope;
  final Widget child;

  /// What the server says it can do. The feed is loaded again when Home turns
  /// on after it was found off (capabilities arrive after sign-in).
  final ValueListenable<CapabilitiesState>? capabilities;

  @override
  State<HomeFeedReload> createState() => _HomeFeedReloadState();
}

class _HomeFeedReloadState extends State<HomeFeedReload> {
  void _changed(String? previous, String? next) {
    if (next != null && mounted) context.read<HomeFeedCubit>().load();
  }

  void _capabilitiesChanged() {
    if (!mounted) return;
    final cubit = context.read<HomeFeedCubit>();
    final waiting =
        cubit.state is HomeFeedUnavailable ||
        cubit.state is HomeFeedIdle ||
        cubit.state is HomeFeedFailed;
    if (waiting &&
        widget.capabilities!.value.isEnabled(ServerFeature.home) &&
        widget.scope.ownerKey != null) {
      cubit.load();
    }
  }

  @override
  void initState() {
    super.initState();
    widget.scope.addListener(_changed);
    widget.capabilities?.addListener(_capabilitiesChanged);
  }

  @override
  void dispose() {
    widget.scope.removeListener(_changed);
    widget.capabilities?.removeListener(_capabilitiesChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

Future<void> _playItem(BuildContext context, HomeItem item) async {
  switch (item.kind) {
    case HomeRefKind.track:
      final state = context.read<TrackBloc>().state;
      final tracks = state is TrackLoaded ? state.tracks : const <Track>[];
      final match = tracks.where((t) => t.id == item.id).firstOrNull;
      if (match == null || !match.isReadyToPlay) {
        showSharedPlayResult(context, SharedPlayResult.notAvailable);
        return;
      }
      context.read<PlayerBloc>().add(
        PlayerQueueSet([match], startTrack: match),
      );
    case HomeRefKind.sharedAsset:
      final result = await playSharedPlayable(
        context,
        SharedPlayable.asset(
          assetId: item.id,
          title: item.title,
          artists: item.artists,
          duration: item.durationMs == null
              ? null
              : Duration(milliseconds: item.durationMs!),
          artworkUrl: cloudArtworkUri(item.id),
        ),
      );
      if (context.mounted) showSharedPlayResult(context, result);
    case HomeRefKind.external:
      if (!getIt.isRegistered<ExternalLibraryPort>()) {
        showSharedPlayResult(context, SharedPlayResult.featureOff);
        return;
      }
      final saved = (await getIt<ExternalLibraryPort>().watch().first)
          .where((e) => e.id == item.id)
          .firstOrNull;
      if (!context.mounted) return;
      if (saved == null) {
        showSharedPlayResult(context, SharedPlayResult.notAvailable);
        return;
      }
      final result = await playSharedPlayable(
        context,
        SharedPlayable(
          provider: saved.provider,
          providerTrackId: saved.providerTrackId,
          title: saved.title,
          artists: [if (saved.artistName != null) saved.artistName!],
          album: saved.albumTitle,
          duration: saved.durationMs == null
              ? null
              : Duration(milliseconds: saved.durationMs!),
        ),
      );
      if (context.mounted) showSharedPlayResult(context, result);
    case HomeRefKind.chartEntry:
      final hint = item.providerHint;
      if (hint == null) {
        showSharedPlayResult(context, SharedPlayResult.notAvailable);
        return;
      }
      final result = await playSharedPlayable(
        context,
        SharedPlayable(
          provider: hint.provider,
          providerTrackId: hint.providerTrackId,
          title: item.title,
          artists: item.artists,
          duration: item.durationMs == null
              ? null
              : Duration(milliseconds: item.durationMs!),
        ),
      );
      if (context.mounted) showSharedPlayResult(context, result);
  }
}

/// The sections themselves, driven by the [HomeFeedCubit] in scope. [onPlay]
/// is injected so the view can be tested without the player.
class HomeFeedSections extends StatelessWidget {
  const HomeFeedSections({
    super.key,
    required this.onPlay,
    this.excludeSections = const {},
    this.horizontalPadding = 24,
  });

  final void Function(HomeItem item) onPlay;
  final Set<HomeSectionId> excludeSections;
  final double horizontalPadding;

  static const _order = [
    HomeSectionId.continueListening,
    HomeSectionId.recommended,
    HomeSectionId.popular,
    HomeSectionId.recentLibrary,
    HomeSectionId.sharedNew,
    HomeSectionId.youtubeTop,
    HomeSectionId.spotifyTop,
    HomeSectionId.soundcloudTop,
  ];

  @override
  Widget build(BuildContext context) =>
      BlocBuilder<HomeFeedCubit, HomeFeedState>(
        builder: (context, state) => switch (state) {
          // Signed out, or the server has Home off: the local Home is all.
          HomeFeedIdle() || HomeFeedUnavailable() => const SizedBox.shrink(),
          HomeFeedLoading() => const Padding(
            padding: EdgeInsets.symmetric(vertical: 24),
            child: Center(
              child: SizedBox.square(
                dimension: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
          ),
          HomeFeedFailed(:final retryable) => _FeedFailed(
            retryable: retryable,
            horizontalPadding: horizontalPadding,
          ),
          HomeFeedLoaded() => Column(
            key: const ValueKey('home-feed-sections'),
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final id in _order)
                if (!excludeSections.contains(id))
                  if (state.section(id) case final section?)
                    _Section(
                      section: section,
                      loadingMore: state.loadingMore.contains(id),
                      horizontalPadding: horizontalPadding,
                      onPlay: onPlay,
                    ),
            ],
          ),
        },
      );
}

String _title(HomeSectionId id) => switch (id) {
  HomeSectionId.continueListening => LocaleKeysV2.homeContinueTitle,
  HomeSectionId.recentLibrary => LocaleKeysV2.homeRecentTitle,
  HomeSectionId.sharedNew => LocaleKeysV2.homeSharedNewTitle,
  HomeSectionId.recommended => LocaleKeysV2.homeRecommendedTitle,
  HomeSectionId.popular => LocaleKeysV2.homePopularTitle,
  HomeSectionId.youtubeTop => LocaleKeysV2.homeYoutubeTopTitle,
  HomeSectionId.spotifyTop => LocaleKeysV2.homeSpotifyTopTitle,
  HomeSectionId.soundcloudTop => LocaleKeysV2.homeSoundcloudTopTitle,
  HomeSectionId.unknown => '',
};

class _Section extends StatelessWidget {
  const _Section({
    required this.section,
    required this.loadingMore,
    required this.horizontalPadding,
    required this.onPlay,
  });

  final HomeSection section;
  final bool loadingMore;
  final double horizontalPadding;
  final void Function(HomeItem) onPlay;

  @override
  Widget build(BuildContext context) {
    final title = _title(section.id);
    // An empty section is simply not shown: no placeholder content.
    if (title.isEmpty) return const SizedBox.shrink();
    if (section.status == HomeSectionStatus.empty || section.items.isEmpty) {
      if (section.status != HomeSectionStatus.degraded) {
        return const SizedBox.shrink();
      }
    }
    final isShared = section.id == HomeSectionId.sharedNew;
    return Padding(
      padding: const EdgeInsets.only(top: 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
            child: AppSectionLabel(context.tr(title)),
          ),
          if (isShared)
            Padding(
              padding: EdgeInsets.fromLTRB(
                horizontalPadding,
                4,
                horizontalPadding,
                0,
              ),
              child: Text(
                context.tr(LocaleKeysV2.homeSharedNewHint),
                style: AppText.bodyM.copyWith(fontSize: 12),
              ),
            ),
          const SizedBox(height: 10),
          if (section.status == HomeSectionStatus.degraded)
            Padding(
              padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
              child: Text(
                context.tr(LocaleKeysV2.homeSectionDegraded),
                key: ValueKey('home-section-degraded-${section.id.name}'),
                style: AppText.bodyM,
              ),
            )
          else
            SizedBox(
              height: 128,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
                itemCount:
                    section.items.length + (section.nextCursor != null ? 1 : 0),
                separatorBuilder: (_, _) => const SizedBox(width: 12),
                itemBuilder: (_, index) {
                  if (index == section.items.length) {
                    return Center(
                      child: loadingMore
                          ? const SizedBox.square(
                              dimension: 20,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : TextButton(
                              key: ValueKey('home-more-${section.id.name}'),
                              onPressed: () => context
                                  .read<HomeFeedCubit>()
                                  .loadMore(section.id),
                              child: Text(
                                context.tr(LocaleKeysV2.homeShowMore),
                              ),
                            ),
                    );
                  }
                  final item = section.items[index];
                  return _ItemCard(item: item, onPlay: () => onPlay(item));
                },
              ),
            ),
        ],
      ),
    );
  }
}

class _ItemCard extends StatelessWidget {
  const _ItemCard({required this.item, required this.onPlay});

  final HomeItem item;
  final VoidCallback onPlay;

  String? _resolveArtworkUrl(BuildContext context) {
    if (item.kind == HomeRefKind.sharedAsset) {
      return cloudArtworkUri(item.id);
    }
    if (item.kind != HomeRefKind.track) return null;
    try {
      final state = context.read<TrackBloc>().state;
      if (state is! TrackLoaded) return null;
      return state.tracks
          .where((t) => t.id == item.id)
          .firstOrNull
          ?.imageUrl;
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final shared = item.kind == HomeRefKind.sharedAsset;
    final rank = item.chart?.rank;
    final artworkUrl = _resolveArtworkUrl(context);
    return Semantics(
      button: true,
      label: '${context.tr(LocaleKeysV2.homePlay)}: ${item.title}',
      child: InkWell(
        key: ValueKey('home-item-${item.kind.name}-${item.id}'),
        onTap: onPlay,
        borderRadius: AppRadius.coverBR,
        child: Container(
          width: 176,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: AppRadius.coverBR,
            border: Border.all(color: AppColors.border),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  if (artworkUrl != null && artworkUrl.isNotEmpty)
                    ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: CachedImage(url: artworkUrl, size: 36),
                    )
                  else ...[
                    if (rank != null) ...[
                      Text(
                        '#$rank',
                        key: ValueKey('home-chart-rank-${item.id}'),
                        style: AppText.label.copyWith(
                          fontSize: 12,
                          color: AppColors.accent,
                        ),
                      ),
                      const SizedBox(width: 6),
                    ],
                    Container(
                      width: 32,
                      height: 32,
                      decoration: BoxDecoration(
                        color: AppColors.surface2,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Icon(
                        shared
                            ? Icons.cloud_queue_rounded
                            : Icons.music_note_rounded,
                        size: 16,
                        color: AppColors.textSub,
                      ),
                    ),
                  ],
                  const Spacer(),
                  if (shared)
                    SharedSaveButton(
                      assetId: item.id,
                      key: ValueKey('home-save-${item.id}'),
                    ),
                  const Icon(Icons.play_arrow_rounded, size: 22),
                ],
              ),
              const Spacer(),
              Text(
                item.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: AppText.bodyL.copyWith(fontSize: 13),
              ),
              Text(
                item.artists.join(', '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppText.bodyM.copyWith(fontSize: 12),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FeedFailed extends StatelessWidget {
  const _FeedFailed({required this.retryable, required this.horizontalPadding});

  final bool retryable;
  final double horizontalPadding;

  @override
  Widget build(BuildContext context) => Padding(
    key: const ValueKey('home-feed-failed'),
    padding: EdgeInsets.fromLTRB(horizontalPadding, 20, horizontalPadding, 0),
    child: Row(
      children: [
        Expanded(
          child: Text(
            context.tr(
              retryable
                  ? LocaleKeysV2.homeFeedOffline
                  : LocaleKeysV2.homeFeedFailed,
            ),
            style: AppText.bodyM,
          ),
        ),
        TextButton(
          key: const ValueKey('home-feed-retry'),
          onPressed: () => context.read<HomeFeedCubit>().load(),
          child: Text(context.tr(LocaleKeysV2.homeRetry)),
        ),
      ],
    ),
  );
}
