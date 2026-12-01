import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/layout/app_layout.dart';
import 'package:owlsonic/core/services/discovery/new_releases_service.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/features/track/bloc/track/track_bloc.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/app_surface.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/cached_image.dart';

/// Home shelf showcasing fresh music releases (personal top artists from the
/// user's library + fresh regional hits) with 1-click instant streaming.
class NewReleasesShelf extends StatefulWidget {
  const NewReleasesShelf({
    super.key,
    this.desktop = false,
    this.horizontalPadding = 0,
  });

  final bool desktop;
  final double horizontalPadding;

  @override
  State<NewReleasesShelf> createState() => _NewReleasesShelfState();
}

class _NewReleasesShelfState extends State<NewReleasesShelf> {
  List<NewReleaseItem> _items = const [];
  String? _loadingItemId;

  @override
  void initState() {
    super.initState();
    if (!getIt.isRegistered<NewReleasesService>()) return;
    final service = getIt<NewReleasesService>();
    final cached = service.peekCached();
    if (cached != null && cached.isNotEmpty) {
      _items = cached;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  List<String> _topLibraryArtists() {
    try {
      final state = context.read<TrackBloc>().state;
      if (state is! TrackLoaded || state.tracks.isEmpty) return const [];
      final counts = <String, int>{};
      for (final Track t in state.tracks) {
        for (final a in t.artists) {
          final name = a.name.trim();
          if (name.length < 2 || name.toLowerCase() == 'unknown artist') {
            continue;
          }
          counts[name] = (counts[name] ?? 0) + 1;
        }
      }
      final sorted = counts.entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value));
      return sorted.take(4).map((e) => e.key).toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  Future<void> _load() async {
    if (!mounted || !getIt.isRegistered<NewReleasesService>()) return;
    final service = getIt<NewReleasesService>();
    final locale = context.locale.languageCode;
    final country = locale == 'ru' ? 'ru' : 'ru';
    final loaded = await service.load(
      favoriteArtists: _topLibraryArtists(),
      country: country,
    );
    if (mounted && loaded.isNotEmpty) {
      setState(() => _items = loaded);
    }
  }

  Future<void> _play(int index) async {
    if (_loadingItemId != null || !getIt.isRegistered<NewReleasesService>()) {
      return;
    }
    final item = _items[index];
    setState(() => _loadingItemId = item.id);
    try {
      final prepared = await getIt<NewReleasesService>().prepareQueue(
        _items,
        index,
      );
      if (!mounted) return;
      context.read<PlayerBloc>().add(
        PlayerQueueSet(prepared.queue, startTrack: prepared.startTrack),
      );
    } finally {
      if (mounted) setState(() => _loadingItemId = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_items.isEmpty) return const SizedBox.shrink();

    return Padding(
      key: const ValueKey('home-new-releases-shelf'),
      padding: const EdgeInsets.only(top: 30),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: EdgeInsets.symmetric(horizontal: widget.horizontalPadding),
            child: Row(
              children: [
                Text(
                  context.tr('home.newReleases'),
                  style: AppText.display3.copyWith(
                    fontSize: 19,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.2,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          if (widget.desktop)
            Padding(
              padding: EdgeInsets.symmetric(
                horizontal: widget.horizontalPadding,
              ),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  const cardWidth = 186.0;
                  const gap = 16.0;
                  final columns = AppLayout.gridColumnCount(
                    availableWidth: constraints.maxWidth,
                    minItemWidth: cardWidth,
                    spacing: gap,
                    minColumns: 2,
                    maxColumns: 5,
                  );
                  final width =
                      (constraints.maxWidth - gap * (columns - 1)) / columns;
                  final shown = _items.length < columns
                      ? _items.length
                      : columns;
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (var i = 0; i < shown; i++) ...[
                        if (i > 0) const SizedBox(width: gap),
                        SizedBox(
                          width: width,
                          child: _ReleaseCard(
                            item: _items[i],
                            busy: _loadingItemId == _items[i].id,
                            onTap: () => _play(i),
                          ),
                        ),
                      ],
                    ],
                  );
                },
              ),
            )
          else
            SizedBox(
              height: 212,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: EdgeInsets.symmetric(
                  horizontal: widget.horizontalPadding,
                ),
                itemCount: _items.length.clamp(0, 12),
                separatorBuilder: (_, _) => const SizedBox(width: 12),
                itemBuilder: (context, i) => SizedBox(
                  width: 148,
                  child: _ReleaseCard(
                    item: _items[i],
                    busy: _loadingItemId == _items[i].id,
                    onTap: () => _play(i),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _ReleaseCard extends StatefulWidget {
  const _ReleaseCard({
    required this.item,
    required this.busy,
    required this.onTap,
  });

  final NewReleaseItem item;
  final bool busy;
  final VoidCallback onTap;

  @override
  State<_ReleaseCard> createState() => _ReleaseCardState();
}

class _ReleaseCardState extends State<_ReleaseCard> {
  bool _hovered = false;

  String? _badgeText(BuildContext context) {
    if (widget.item.fromYourArtist) {
      return context.tr('home.fromYourArtists');
    }
    final d = widget.item.releaseDate;
    if (d == null) return null;
    return DateFormat.MMMd(context.locale.languageCode).format(d);
  }

  @override
  Widget build(BuildContext context) {
    final badge = _badgeText(context);
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: _hovered
                ? AppColors.surface2.withValues(alpha: 0.72)
                : AppColors.surface.withValues(alpha: 0.45),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: _hovered
                  ? AppColors.borderAct
                  : AppColors.border.withValues(alpha: 0.55),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              AspectRatio(
                aspectRatio: 1,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: LayoutBuilder(
                        builder: (context, c) => CachedImage(
                          url: widget.item.artworkUrl,
                          size: c.maxWidth,
                          fallback: Container(
                            color: AppColors.surface2,
                            child: const Icon(
                              Icons.music_note_rounded,
                              size: 32,
                              color: AppColors.muted,
                            ),
                          ),
                        ),
                      ),
                    ),
                    if (badge != null)
                      Positioned(
                        left: 6,
                        top: 6,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: widget.item.fromYourArtist
                                ? AppColors.text
                                : AppColors.bg.withValues(alpha: 0.8),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            badge,
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              color: widget.item.fromYourArtist
                                  ? AppColors.bg
                                  : AppColors.text,
                            ),
                          ),
                        ),
                      ),
                    Positioned(
                      right: 8,
                      bottom: 8,
                      child: AnimatedSlide(
                        duration: const Duration(milliseconds: 150),
                        offset: _hovered || widget.busy
                            ? Offset.zero
                            : const Offset(0, 0.25),
                        child: AnimatedOpacity(
                          duration: const Duration(milliseconds: 150),
                          opacity: _hovered || widget.busy ? 1.0 : 0.0,
                          child: Container(
                            width: 36,
                            height: 36,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: AppColors.text,
                              boxShadow: [
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.45),
                                  blurRadius: 10,
                                  offset: const Offset(0, 4),
                                ),
                              ],
                            ),
                            child: widget.busy
                                ? const Padding(
                                    padding: EdgeInsets.all(10),
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: AppColors.bg,
                                    ),
                                  )
                                : const Icon(
                                    Icons.play_arrow_rounded,
                                    size: 22,
                                    color: AppColors.bg,
                                  ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              Text(
                widget.item.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppText.bodyL.copyWith(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                widget.item.artistName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppText.bodyM.copyWith(
                  fontSize: 12,
                  color: AppColors.textSub,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
