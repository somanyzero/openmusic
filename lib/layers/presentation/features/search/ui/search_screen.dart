import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:owlsonic/core/app_router/app_router_names.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/layout/adaptive_presentation.dart';
import 'package:owlsonic/core/layout/app_layout.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/core/utils/locale_keys_v2.dart';
import 'package:owlsonic/core/services/playback/catalog_preview_candidates.dart';
import 'package:owlsonic/core/services/playback/search_preview_launcher.dart';
import 'package:owlsonic/layers/domain/entities/catalog/catalog_models.dart';
import 'package:owlsonic/layers/domain/entities/resolved_track_input.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/repositories/search_source.dart';
import 'package:owlsonic/layers/presentation/features/catalog/bloc/catalog_search_cubit.dart';
import 'package:owlsonic/layers/presentation/features/catalog/ui/catalog_playback.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/features/search/bloc/search/search_bloc.dart';
import 'package:owlsonic/layers/presentation/features/track/bloc/add_track/add_track_bloc.dart';
import 'package:owlsonic/layers/presentation/features/track/bloc/track/track_bloc.dart';
import 'package:owlsonic/layers/presentation/features/track/ui/widgets/add_track_sheet.dart';
import 'package:owlsonic/layers/presentation/features/track/ui/widgets/track_item.dart';
import 'package:owlsonic/layers/presentation/shared/models/ui_error_localization.dart';
import 'package:owlsonic/layers/presentation/shared/playback/preview_quick_actions.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/cached_image.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/desktop_state_view.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/snackbars/custom_snack_bar.dart';

class SearchScreen extends StatefulWidget {
  const SearchScreen({super.key, this.catalog});

  final CatalogSearchCubit? catalog;

  /// Incremented when `Cmd+K` / `Ctrl+K` or a sidebar click wants the search
  /// field focused (and its query selected) even if `/search` is already open.
  static final ValueNotifier<int> focusRequests = ValueNotifier<int>(0);

  static void requestFocus() => focusRequests.value++;

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

sealed class _ExternalRow {
  const _ExternalRow();
}

final class _SectionHeaderRow extends _ExternalRow {
  const _SectionHeaderRow(this.title);
  final String title;
}

final class _PreviewItemRow extends _ExternalRow {
  const _PreviewItemRow(this.preview, this.selectableIndex);
  final TrackPreview preview;
  final int selectableIndex;
}

final class _CatalogItemRow extends _ExternalRow {
  const _CatalogItemRow(this.track, this.selectableIndex);
  final CatalogTrack track;
  final int selectableIndex;
}

final class _NoteRow extends _ExternalRow {
  const _NoteRow(this.message);
  final String message;
}

final class _LoadingRow extends _ExternalRow {
  const _LoadingRow();
}

class _SearchScreenState extends State<SearchScreen> {
  final _searchController = TextEditingController();
  final _focusNode = FocusNode();
  final _scrollController = ScrollController();
  final bool _isLocalSearch = false;
  late final CatalogSearchCubit _catalog =
      widget.catalog ?? getIt<CatalogSearchCubit>();
  bool get _ownsCatalog => widget.catalog == null;
  int _selectedIndex = 0;
  String? _preparingPreviewKey;
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    final initial = context.read<SearchBloc>().state;
    if (initial is SearchLoaded && initial.query.isNotEmpty) {
      _searchController.text = initial.query;
      _searchController.selection = TextSelection.collapsed(
        offset: initial.query.length,
      );
      if (_ownsCatalog) {
        _catalog.queryChanged(initial.query);
      }
    } else if (initial is! SearchInitial) {
      context.read<SearchBloc>().add(const ClearSearchEvent());
    }
    _searchController.addListener(_onSearchChanged);
    _scrollController.addListener(_onScroll);
    SearchScreen.focusRequests.addListener(_handleExternalFocusRequest);
  }

  void _handleExternalFocusRequest() {
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _focusNode.requestFocus();
      final text = _searchController.text;
      if (text.isNotEmpty) {
        _searchController.selection = TextSelection(
          baseOffset: 0,
          extentOffset: text.length,
        );
      }
    });
  }

  @override
  void dispose() {
    SearchScreen.focusRequests.removeListener(_handleExternalFocusRequest);
    _debounce?.cancel();
    _focusNode.dispose();
    _searchController.dispose();
    _scrollController.dispose();
    if (_ownsCatalog) _catalog.close();
    super.dispose();
  }

  void _onSearchChanged() {
    _selectedIndex = 0;
    final query = _searchController.text.trim();

    if (query.isEmpty) {
      _debounce?.cancel();
      context.read<SearchBloc>().add(const ClearSearchEvent());
      _catalog.queryChanged('');
      return;
    }

    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 350), () {
      if (!mounted) return;
      context.read<SearchBloc>().add(SearchExternalEvent(query));
      _catalog.queryChanged(query);
    });
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    if (_scrollController.position.pixels <
        _scrollController.position.maxScrollExtent - 200) {
      return;
    }

    if (_catalog.state.hasMore && !_catalog.state.loadingMore) {
      _catalog.loadMore();
    }

    final state = context.read<SearchBloc>().state;
    if (state is SearchLoaded &&
        !state.isLocal &&
        state.hasMore &&
        !state.loadingMore) {
      context.read<SearchBloc>().add(const LoadMoreSearchEvent());
    }
  }

  void _showSelectedResult() {
    if (!_scrollController.hasClients) return;
    final target = (_selectedIndex * 64.0).clamp(
      0.0,
      _scrollController.position.maxScrollExtent,
    );
    final current = _scrollController.position.pixels;
    final viewport = _scrollController.position.viewportDimension;
    if (target < current || target + 64 > current + viewport) {
      _scrollController.animateTo(
        target < current ? target : target + 64 - viewport,
        duration: const Duration(milliseconds: 140),
        curve: Curves.easeOut,
      );
    }
  }

  List<Object> _orderedExternalSelectable(
    SearchState state,
    CatalogSearchState catalog,
  ) {
    final previews = state is SearchLoaded
        ? state.trackPreviews
        : const <TrackPreview>[];
    final soundcloud = previews
        .where((p) => p.source.name == 'soundcloud')
        .toList(growable: false);
    final youtube = previews
        .where((p) => p.source.name == 'youtube')
        .toList(growable: false);
    final catalogTracks = catalog.items.whereType<CatalogTrack>().toList(
      growable: false,
    );
    return <Object>[...soundcloud, ...youtube, ...catalogTracks];
  }

  Future<void> _playPreviewRow(TrackPreview preview) async {
    final key = '${preview.source.name}:${preview.id}';
    if (_preparingPreviewKey == key) return;
    setState(() => _preparingPreviewKey = key);
    try {
      await playPreviewWithoutSaving(
        context,
        preview,
        onImport: () => _openPreview(preview),
      );
    } finally {
      if (mounted && _preparingPreviewKey == key) {
        setState(() => _preparingPreviewKey = null);
      }
    }
  }

  Future<void> _playFromCatalog(CatalogTrack track) async {
    final outcome = await playCatalogTrack(context, track);
    if (!mounted) return;
    if (outcome == CatalogPlayOutcome.started) return;

    // Fallback to direct provider stream (SoundCloud / YouTube) when the
    // OwlSonic server pool does not yet hold verified audio for this recording.
    if (getIt.isRegistered<SearchSource>() &&
        getIt.isRegistered<SearchPreviewLauncher>()) {
      try {
        final query = '${track.artistLine} ${track.title}'.trim();
        final searchSource = getIt<SearchSource>();
        final launcher = getIt<SearchPreviewLauncher>();
        final triedIds = <String>{};

        Future<bool> tryResults(List<TrackPreview> results) async {
          final candidates = rankPreviewCandidates(
            results,
            title: track.title,
            artist: track.artistLine,
            duration: track.duration,
          );
          for (final candidate in candidates) {
            final key = '${candidate.source.name}:${candidate.id}';
            if (!triedIds.add(key)) continue;
            final enriched = candidate.copyWith(
              title: track.title,
              artist: track.artistLine,
              album: track.album?.title ?? candidate.album,
            );
            final launch = await launcher.prepare(enriched);
            if (!mounted) return true;
            if (launch.track != null) {
              context.read<PlayerBloc>().add(
                PlayerQueueSet([launch.track!], startTrack: launch.track),
              );
              return true;
            }
          }
          return false;
        }

        final fast = await searchSource.searchFastTrack(query);
        if (!mounted) return;
        final targetDuration = track.duration;
        final fastClose = targetDuration == null
            ? fast
            : fast
                  .where(
                    (c) =>
                        c.duration != null &&
                        (c.duration!.inSeconds - targetDuration.inSeconds)
                                .abs() <=
                            12,
                  )
                  .toList(growable: false);
        if (fastClose.isNotEmpty && await tryResults(fastClose)) return;

        final full = await searchSource.searchExternal(query);
        if (!mounted) return;
        if (await tryResults(full)) return;
      } on Object {
        // Fall through to standard catalog snackbar outcome on provider errors.
      }
    }

    if (!mounted) return;
    switch (outcome) {
      case CatalogPlayOutcome.started:
        return;
      case CatalogPlayOutcome.noStream:
        CustomSnackBar.info(
          context,
          context.tr(LocaleKeysV2.catalogPlayNoStream),
        );
      case CatalogPlayOutcome.busy:
        CustomSnackBar.warning(
          context,
          context.tr(LocaleKeysV2.catalogPlayTempUnavailable),
        );
      case CatalogPlayOutcome.featureOff:
        CustomSnackBar.info(
          context,
          context.tr(LocaleKeysV2.homePlayFeatureOff),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final desktop = AppLayout.isDesktopPlatform;
    final shortcutLabel = Theme.of(context).platform == TargetPlatform.macOS
        ? '⌘K'
        : 'Ctrl+K';

    return Focus(
      onKeyEvent: (node, event) {
        if (!desktop || event is! KeyDownEvent) {
          return KeyEventResult.ignored;
        }
        if (event.logicalKey == LogicalKeyboardKey.escape) {
          if (_searchController.text.isNotEmpty) {
            _searchController.clear();
            return KeyEventResult.handled;
          }
          if (_focusNode.hasFocus) {
            _focusNode.unfocus();
            return KeyEventResult.handled;
          }
          if (Navigator.of(context).canPop()) {
            Navigator.of(context).pop();
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        }
        final state = context.read<SearchBloc>().state;
        final catalogState = _catalog.state;
        final isLocal = state is SearchLoaded && state.isLocal;
        final externalItems = isLocal
            ? const <Object>[]
            : _orderedExternalSelectable(state, catalogState);
        final count = isLocal ? state.tracks.length : externalItems.length;
        if (count == 0) return KeyEventResult.ignored;

        if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
          setState(
            () => _selectedIndex = (_selectedIndex + 1).clamp(0, count - 1),
          );
          _showSelectedResult();
          return KeyEventResult.handled;
        }
        if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
          setState(
            () => _selectedIndex = (_selectedIndex - 1).clamp(0, count - 1),
          );
          _showSelectedResult();
          return KeyEventResult.handled;
        }
        if (event.logicalKey == LogicalKeyboardKey.enter) {
          final safeIndex = _selectedIndex.clamp(0, count - 1);
          if (isLocal) {
            final selected = state.tracks[safeIndex];
            if (selected.isReadyToPlay) {
              context.read<PlayerBloc>().add(
                PlayerQueueSet(state.tracks, startTrack: selected),
              );
              if (!desktop) AdaptivePresentation.close(context);
            }
          } else {
            final item = externalItems[safeIndex];
            if (item is TrackPreview) {
              _playPreviewRow(item);
            } else if (item is CatalogTrack) {
              _playFromCatalog(item);
            }
          }
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: Scaffold(
        backgroundColor: AppColors.bg,
        appBar: AppBar(
          backgroundColor: AppColors.bg,
          scrolledUnderElevation: 0,
          automaticallyImplyLeading: !desktop,
          leading: desktop
              ? null
              : IconButton(
                  icon: const Icon(Icons.arrow_back, color: AppColors.textSub),
                  onPressed: () => AdaptivePresentation.close(context),
                ),
          title: Text(
            context.tr('search.title'),
            style: desktop ? AppText.display2 : AppText.display3,
          ),
        ),
        body: SafeArea(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
                child: TextField(
                  key: const ValueKey('search-input-field'),
                  controller: _searchController,
                  focusNode: _focusNode,
                  autofocus: true,
                  style: GoogleFonts.figtree(
                    color: AppColors.text,
                    fontSize: 14,
                  ),
                  decoration: InputDecoration(
                    hintText: context.tr('search.hint'),
                    hintStyle: GoogleFonts.figtree(
                      color: AppColors.textSub,
                      fontSize: 14,
                    ),
                    prefixIcon: const Icon(
                      Icons.search,
                      color: AppColors.textSub,
                      size: 20,
                    ),
                    suffixIcon: ValueListenableBuilder(
                      valueListenable: _searchController,
                      builder: (_, value, _) {
                        if (value.text.isNotEmpty) {
                          return IconButton(
                            icon: const Icon(
                              Icons.close,
                              color: AppColors.muted,
                              size: 18,
                            ),
                            onPressed: _searchController.clear,
                          );
                        }
                        if (!desktop) return const SizedBox.shrink();
                        return Padding(
                          padding: const EdgeInsets.only(right: 12),
                          child: Center(
                            widthFactor: 1,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: AppColors.surface2,
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(color: AppColors.border),
                              ),
                              child: Text(
                                shortcutLabel,
                                style: AppText.bodyXS.copyWith(
                                  color: AppColors.muted,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                    filled: true,
                    fillColor: AppColors.surface,
                    contentPadding: const EdgeInsets.symmetric(vertical: 12),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(AppRadius.m),
                      borderSide: const BorderSide(color: AppColors.border),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(AppRadius.m),
                      borderSide: const BorderSide(color: AppColors.border),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(AppRadius.m),
                      borderSide: const BorderSide(
                        color: AppColors.textSub,
                        width: 1,
                      ),
                    ),
                  ),
                ),
              ),
              if (!_isLocalSearch)
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 4, 24, 4),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      context.tr('search.onlineHint'),
                      key: const ValueKey('search-online-hint'),
                      style: AppText.bodyXS.copyWith(color: AppColors.textSub),
                    ),
                  ),
                ),
              Expanded(
                child: BlocBuilder<CatalogSearchCubit, CatalogSearchState>(
                  bloc: _catalog,
                  builder: (context, catalog) =>
                      BlocBuilder<SearchBloc, SearchState>(
                        builder: (context, state) =>
                            _buildResults(context, state, catalog),
                      ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildResults(
    BuildContext context,
    SearchState state,
    CatalogSearchState catalog,
  ) {
    final catalogTracks = catalog.items.whereType<CatalogTrack>().toList();

    if (state is SearchInitial) return _buildIdle(context);

    if (state is SearchLoading) {
      if (catalogTracks.isNotEmpty) {
        return _buildExternalList(
          const SearchLoaded(isLocal: false, loadingMore: true),
          catalog,
          externalLoading: true,
        );
      }
      if (AppLayout.isDesktopPlatform) {
        return DesktopStateView(
          icon: Icons.search,
          title: context.tr('common.loading'),
          loading: true,
        );
      }
      return const Center(
        child: CircularProgressIndicator(
          color: AppColors.accent,
          strokeWidth: 1.5,
        ),
      );
    }

    if (state is SearchError) {
      if (catalogTracks.isNotEmpty) {
        return _buildExternalList(
          const SearchLoaded(isLocal: false),
          catalog,
          providerError: state.error.localized(context),
        );
      }
      if (AppLayout.isDesktopPlatform) {
        return DesktopStateView(
          icon: Icons.error_outline,
          title: state.error.localized(context),
          actionLabel: context.tr('common.retry'),
          onAction: _onSearchChanged,
        );
      }
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                state.error.localized(context),
                style: AppText.bodyM,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 12),
              TextButton(
                onPressed: _onSearchChanged,
                child: Text(context.tr('common.retry')),
              ),
            ],
          ),
        ),
      );
    }

    if (state is SearchLoaded) {
      if (state.isLocal) {
        if (state.tracks.isEmpty) return _buildEmptyResult();
        return _buildLocalList(context, state);
      } else {
        if (state.trackPreviews.isEmpty &&
            catalogTracks.isEmpty &&
            catalog.status != CatalogSearchStatus.loading) {
          return _buildEmptyResult();
        }
        return _buildExternalList(state, catalog);
      }
    }

    return const SizedBox.shrink();
  }

  Widget _buildLocalList(BuildContext context, SearchLoaded state) {
    final tracks = state.tracks;

    return BlocSelector<
      PlayerBloc,
      PlayerState,
      ({String? currentTrackId, bool isPlaying})
    >(
      selector: (s) =>
          (currentTrackId: s.currentTrack?.id, isPlaying: s.isPlaying),
      builder: (context, playerSel) {
        return ListView.builder(
          controller: _scrollController,
          padding: const EdgeInsets.only(top: 8, bottom: 16),
          itemCount: tracks.length + (state.loadingMore ? 1 : 0),
          itemBuilder: (context, index) {
            if (index >= tracks.length) {
              return const Padding(
                padding: EdgeInsets.symmetric(vertical: 20),
                child: Center(
                  child: CircularProgressIndicator(
                    color: AppColors.accent,
                    strokeWidth: 1.5,
                  ),
                ),
              );
            }
            final track = tracks[index];
            if (AppLayout.isDesktopPlatform) {
              return SizedBox(
                height: 60,
                child: ColoredBox(
                  color: index == _selectedIndex
                      ? AppColors.surface2
                      : Colors.transparent,
                  child: InkWell(
                    onHover: (hovered) {
                      if (hovered && _selectedIndex != index) {
                        setState(() => _selectedIndex = index);
                      }
                    },
                    onTap: track.isReadyToPlay
                        ? () {
                            setState(() => _selectedIndex = index);
                            context.read<PlayerBloc>().add(
                              PlayerQueueSet(tracks, startTrack: track),
                            );
                          }
                        : null,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 24),
                      child: Row(
                        children: [
                          CachedImage(url: track.imageUrl, size: 40),
                          const SizedBox(width: 14),
                          Expanded(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  track.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: AppText.bodyM,
                                ),
                                Text(
                                  track.artists
                                      .map((artist) => artist.name)
                                      .join(', '),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: AppText.bodyS,
                                ),
                              ],
                            ),
                          ),
                          if (playerSel.currentTrackId == track.id)
                            Icon(
                              playerSel.isPlaying
                                  ? Icons.graphic_eq
                                  : Icons.pause,
                              size: 18,
                              color: AppColors.accent,
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            }
            return TrackItem(
              track: track,
              isPlaying:
                  playerSel.currentTrackId == track.id && playerSel.isPlaying,
              isCurrent: playerSel.currentTrackId == track.id,
              isAvailable: track.isReadyToPlay,
              onTap: () {
                if (!track.isReadyToPlay) return;
                _selectedIndex = index;
                context.read<PlayerBloc>().add(
                  PlayerQueueSet(tracks, startTrack: track),
                );
              },
            );
          },
        );
      },
    );
  }

  Widget _buildExternalList(
    SearchLoaded state,
    CatalogSearchState catalog, {
    String? providerError,
    bool externalLoading = false,
  }) {
    final previews = state.trackPreviews;
    final soundcloud = previews
        .where((p) => p.source.name == 'soundcloud')
        .toList(growable: false);
    final youtube = previews
        .where((p) => p.source.name == 'youtube')
        .toList(growable: false);
    final catalogTracks = catalog.items.whereType<CatalogTrack>().toList(
      growable: false,
    );

    var nextSelectable = 0;
    final rows = <_ExternalRow>[
      const _SectionHeaderRow('SoundCloud'),
      if (externalLoading)
        _NoteRow(context.tr('common.loading'))
      else if (providerError != null && soundcloud.isEmpty)
        _NoteRow(providerError)
      else if (soundcloud.isEmpty)
        _NoteRow(context.tr('search.noTracks'))
      else
        for (final p in soundcloud) _PreviewItemRow(p, nextSelectable++),
      const _SectionHeaderRow('YouTube'),
      if (externalLoading)
        _NoteRow(context.tr('common.loading'))
      else if (providerError != null && youtube.isEmpty)
        _NoteRow(providerError)
      else if (youtube.isEmpty)
        _NoteRow(context.tr('search.noTracks'))
      else
        for (final p in youtube) _PreviewItemRow(p, nextSelectable++),
      const _SectionHeaderRow('OwlSonic'),
      for (final t in catalogTracks) _CatalogItemRow(t, nextSelectable++),
      if (catalog.status == CatalogSearchStatus.loading &&
          catalogTracks.isEmpty)
        _NoteRow(context.tr('common.loading'))
      else if (catalog.status == CatalogSearchStatus.failed &&
          catalogTracks.isEmpty)
        _NoteRow(context.tr('catalog.failure.server'))
      else if (catalogTracks.isEmpty)
        _NoteRow(context.tr('catalog.empty')),
      if (state.loadingMore || catalog.loadingMore) const _LoadingRow(),
    ];

    return ListView.builder(
      controller: _scrollController,
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 16),
      itemCount: rows.length,
      itemBuilder: (context, index) => switch (rows[index]) {
        _SectionHeaderRow(:final title) => _sectionTitle(title),
        _PreviewItemRow(:final preview, :final selectableIndex) =>
          _buildPreviewTile(
            preview,
            selected:
                AppLayout.isDesktopPlatform &&
                selectableIndex == _selectedIndex,
          ),
        _CatalogItemRow(:final track, :final selectableIndex) => _catalogTile(
          track,
          selected:
              AppLayout.isDesktopPlatform && selectableIndex == _selectedIndex,
        ),
        _NoteRow(:final message) => Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text(
            message,
            style: AppText.bodyS.copyWith(color: AppColors.textSub),
          ),
        ),
        _LoadingRow() => const Padding(
          padding: EdgeInsets.symmetric(vertical: 20),
          child: Center(
            child: CircularProgressIndicator(
              color: AppColors.accent,
              strokeWidth: 1.5,
            ),
          ),
        ),
      },
    );
  }

  Widget _sectionTitle(String title) => Padding(
    padding: const EdgeInsets.fromLTRB(0, 14, 0, 8),
    child: Text(title, style: AppText.label),
  );

  Widget _catalogTile(CatalogTrack track, {bool selected = false}) => Container(
    margin: const EdgeInsets.only(bottom: 6),
    decoration: BoxDecoration(
      color: selected ? AppColors.surface2 : Colors.transparent,
      borderRadius: BorderRadius.circular(AppRadius.s),
    ),
    child: ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 8),
      title: Text(track.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        track.artistLine,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      onTap: () => context.pushNamed(
        AppRouterNames.catalogTrack,
        pathParameters: {'id': track.id},
        extra: track,
      ),
      trailing: IconButton(
        tooltip: context.tr('catalog.play'),
        icon: const Icon(Icons.play_arrow_rounded),
        onPressed: () => _playFromCatalog(track),
      ),
    ),
  );

  Widget _buildEmptyResult() {
    return Align(
      alignment: Alignment.topCenter,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 32, 24, 0),
        child: Text(
          context.tr('search.noTracks'),
          style: AppText.bodyL.copyWith(color: AppColors.textSub),
          textAlign: TextAlign.center,
        ),
      ),
    );
  }

  /// Before typing: a short hint, plus suggestions taken from the actual
  /// library (its most common artists). Nothing is invented.
  Widget _buildIdle(BuildContext context) {
    final trackState = context.watch<TrackBloc>().state;
    final counts = <String, int>{};
    if (_isLocalSearch && trackState is TrackLoaded) {
      for (final track in trackState.tracks) {
        for (final artist in track.artists) {
          final name = artist.name.trim();
          if (name.isNotEmpty) counts[name] = (counts[name] ?? 0) + 1;
        }
      }
    }
    final suggestions =
        (counts.entries.toList()..sort((a, b) => b.value.compareTo(a.value)))
            .take(8)
            .map((e) => e.key)
            .toList(growable: false);
    return SingleChildScrollView(
      key: const ValueKey('search-idle'),
      padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            context.tr(_isLocalSearch ? 'search.start' : 'search.onlineStart'),
            style: AppText.bodyM,
          ),
          if (suggestions.isNotEmpty) ...[
            const SizedBox(height: 20),
            Text(
              context.tr('search.suggestions').toUpperCase(),
              style: AppText.label,
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final name in suggestions)
                  _ModeChip(
                    key: ValueKey('search-suggestion-$name'),
                    label: name,
                    selected: false,
                    onTap: () {
                      _searchController.text = name;
                      _searchController.selection = TextSelection.collapsed(
                        offset: name.length,
                      );
                    },
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildPreviewTile(TrackPreview preview, {bool selected = false}) {
    final rowKey = '${preview.source.name}:${preview.id}';
    final isPreparing = _preparingPreviewKey == rowKey;
    return InkWell(
      onHover: (hovered) {
        if (hovered && getIt.isRegistered<SearchPreviewLauncher>()) {
          getIt<SearchPreviewLauncher>().warm(preview);
        }
      },
      onTap: isPreparing ? null : () => _playPreviewRow(preview),
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: selected ? AppColors.surface2 : AppColors.surface,
          borderRadius: BorderRadius.circular(AppRadius.m),
          border: Border.all(
            color: selected || isPreparing
                ? AppColors.borderAct
                : AppColors.border,
          ),
        ),
        child: Row(
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(AppRadius.s),
                color: AppColors.surface2,
                border: Border.all(color: AppColors.border),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(AppRadius.s),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    CachedImage(url: preview.artworkUrl, size: 40),
                    if (isPreparing)
                      const ColoredBox(
                        color: Color(0xAA000000),
                        child: Center(
                          child: SizedBox(
                            width: 16,
                            height: 16,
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
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    preview.title,
                    style: GoogleFonts.figtree(
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                      color: AppColors.text,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    preview.artist,
                    style: GoogleFonts.figtree(
                      fontSize: 12,
                      color: AppColors.textSub,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  PreviewSourceLine(preview: preview),
                ],
              ),
            ),
            const SizedBox(width: 12),
            Text(
              _formatDuration(preview.duration ?? Duration.zero),
              style: GoogleFonts.figtree(fontSize: 12, color: AppColors.muted),
            ),
            PreviewQuickActions(
              preview: preview,
              onImport: () => _openPreview(preview),
            ),
          ],
        ),
      ),
    );
  }

  void _openPreview(TrackPreview preview) {
    FocusScope.of(context).unfocus();
    context.read<AddTrackBloc>().add(
      UseResolvedTrackInput(ResolvedTrackInput.single(preview)),
    );
    AdaptivePresentation.showPopover<void>(
      context,
      width: 440,
      maxHeight: 500,
      builder: (_) => AddTrackSheet(url: preview.originalUrl, preview: preview),
    );
  }

  String _formatDuration(Duration d) {
    final m = d.inMinutes;
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }
}

class _ModeChip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _ModeChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(AppRadius.pill),
      child: AnimatedContainer(
        duration: AppAnim.fast,
        constraints: const BoxConstraints(minHeight: 40),
        alignment: Alignment.center,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        decoration: BoxDecoration(
          color: selected ? AppColors.surface2 : Colors.transparent,
          borderRadius: BorderRadius.circular(AppRadius.pill),
          border: Border.all(
            color: selected ? AppColors.borderAct : AppColors.border,
          ),
        ),
        child: Text(
          label,
          style: AppText.bodyS.copyWith(
            color: selected ? AppColors.text : AppColors.textSub,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
      ),
    );
  }
}
