import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:owlsonic/core/app_router/app_router_names.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/cloud/discover_ranker.dart';
import 'package:owlsonic/core/services/cloud/discover_service.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_artwork.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_models.dart';
import 'package:owlsonic/layers/domain/repositories/listening_summary_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_embedding_repository.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/cached_image.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/snackbars/custom_snack_bar.dart';

class DiscoverPane extends StatefulWidget {
  const DiscoverPane({super.key, this.service, this.ranker, this.scope});

  final DiscoverService? service;
  final DiscoverRanker? ranker;
  final AccountScope? scope;

  @override
  State<DiscoverPane> createState() => _DiscoverPaneState();
}

class _DiscoverPaneState extends State<DiscoverPane> {
  final _items = <DiscoverCandidate>[];
  String? _cursor;
  bool _loading = false;
  bool _hasMore = true;
  bool _failed = false;
  bool _needsAccount = false;
  final _adding = <String>{};
  int _generation = 0;
  void Function(String?, String?)? _scopeListener;

  DiscoverService? get _service =>
      widget.service ??
      (getIt.isRegistered<DiscoverService>() ? getIt<DiscoverService>() : null);

  AccountScope? get _scope =>
      widget.scope ??
      (getIt.isRegistered<AccountScope>() ? getIt<AccountScope>() : null);

  DiscoverRanker? get _ranker {
    if (widget.ranker != null) return widget.ranker;
    if (!getIt.isRegistered<ListeningSummaryRepository>() ||
        !getIt.isRegistered<TrackEmbeddingRepository>()) {
      return null;
    }
    return DiscoverRanker(
      listening: getIt<ListeningSummaryRepository>(),
      embeddings: getIt<TrackEmbeddingRepository>(),
    );
  }

  @override
  void initState() {
    super.initState();
    final scope = _scope;
    if (scope != null) {
      _scopeListener = (_, _) => _resetAndReload();
      scope.addListener(_scopeListener!);
    }
    unawaited(_load());
  }

  @override
  void dispose() {
    if (_scopeListener != null) {
      _scope?.removeListener(_scopeListener!);
    }
    super.dispose();
  }

  void _resetAndReload() {
    _generation++;
    if (!mounted) return;
    setState(() {
      _items.clear();
      _adding.clear();
      _cursor = null;
      _loading = false;
      _hasMore = true;
      _failed = false;
      _needsAccount = false;
    });
    unawaited(_load());
  }

  Future<void> _load() async {
    final service = _service;
    if (service == null) {
      if (mounted) {
        setState(() {
          _hasMore = false;
          _loading = false;
        });
      }
      return;
    }
    if (_loading || !_hasMore) return;
    final generation = _generation;
    setState(() {
      _loading = true;
      _failed = false;
      _needsAccount = false;
    });
    try {
      final page = await service.candidates(cursor: _cursor);
      if (!mounted || generation != _generation) return;
      final seen = {for (final existing in _items) existing.trackId};
      final fresh = <DiscoverCandidate>[
        for (final candidate in page.items)
          if (seen.add(candidate.trackId)) candidate,
      ];
      final ranker = _ranker;
      final rankedPage = ranker == null ? fresh : await ranker.rank(fresh);
      if (!mounted || generation != _generation) return;
      setState(() {
        _items.addAll(rankedPage);
        _cursor = page.nextCursor;
        _hasMore = page.hasMore && page.nextCursor != null;
      });
    } on OwlSonicApiException catch (error) {
      if (mounted && generation == _generation) {
        setState(() {
          if (error.isUnauthorized) {
            _needsAccount = true;
          } else {
            _failed = true;
          }
        });
      }
    } on Object {
      if (mounted && generation == _generation) {
        setState(() => _failed = true);
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _add(DiscoverCandidate candidate) async {
    final service = _service;
    if (service == null || !_adding.add(candidate.trackId)) return;
    final generation = _generation;
    setState(() {});
    try {
      await service.add(candidate.trackId);
      if (!mounted || generation != _generation) return;
      setState(
        () => _items.removeWhere((item) => item.trackId == candidate.trackId),
      );
      CustomSnackBar.success(context, context.tr('discover.added'));
    } on Object {
      if (!mounted || generation != _generation) return;
      CustomSnackBar.error(context, context.tr('discover.addFailed'));
    } finally {
      _adding.remove(candidate.trackId);
      if (mounted) setState(() {});
    }
  }

  static String _formatDuration(Duration duration) {
    final totalSec = duration.inSeconds;
    if (totalSec <= 0) return '';
    final m = totalSec ~/ 60;
    final s = (totalSec % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    if (_items.isEmpty && _loading) {
      return const Center(
        child: CircularProgressIndicator(
          color: AppColors.accent,
          strokeWidth: 1.5,
        ),
      );
    }
    if (_items.isEmpty && _needsAccount) {
      return Center(
        child: Padding(
          key: const ValueKey('discover-sign-in-prompt'),
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                context.tr('catalog.failure.accountRequired'),
                style: AppText.bodyM,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 16),
              FilledButton(
                key: const ValueKey('discover-sign-in'),
                onPressed: () => context.pushNamed(AppRouterNames.account),
                child: Text(context.tr('catalog.signIn')),
              ),
            ],
          ),
        ),
      );
    }
    if (_items.isEmpty && _failed) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.cloud_off_rounded,
                size: 32,
                color: AppColors.muted,
              ),
              const SizedBox(height: 12),
              TextButton(
                onPressed: _load,
                child: Text(context.tr('common.retry')),
              ),
            ],
          ),
        ),
      );
    }
    if (_items.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.explore_outlined,
                size: 36,
                color: AppColors.muted2,
              ),
              const SizedBox(height: 12),
              Text(
                context.tr('discover.empty'),
                style: AppText.bodyM,
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      );
    }
    return ListView.separated(
      key: const ValueKey('discover-list'),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      itemCount: _items.length + 1,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        if (index == _items.length) {
          if (_failed) {
            return Center(
              child: TextButton(
                onPressed: _load,
                child: Text(context.tr('common.retry')),
              ),
            );
          }
          if (!_hasMore) return const SizedBox.shrink();
          return Center(
            child: _loading
                ? const Padding(
                    padding: EdgeInsets.symmetric(vertical: 12),
                    child: SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        color: AppColors.accent,
                        strokeWidth: 1.5,
                      ),
                    ),
                  )
                : TextButton(
                    onPressed: _load,
                    child: Text(context.tr('discover.more')),
                  ),
          );
        }
        final item = _items[index];
        final isAdding = _adding.contains(item.trackId);
        final durationText = _formatDuration(item.duration);
        final subtitleParts = [
          if (item.artistName != null && item.artistName!.isNotEmpty)
            item.artistName!,
          if (item.albumTitle != null && item.albumTitle!.isNotEmpty)
            item.albumTitle!,
        ];
        return Container(
          key: ValueKey('discover-${item.trackId}'),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: BorderRadius.circular(AppRadius.m),
            border: Border.all(color: AppColors.border),
          ),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: ColoredBox(
                  color: AppColors.surface2,
                  child: CachedImage(
                    url: item.hasArtwork ? cloudArtworkUri(item.trackId) : null,
                    size: 44,
                    fallback: const Icon(
                      Icons.music_note_rounded,
                      size: 20,
                      color: AppColors.muted,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppText.bodyM.copyWith(
                        color: AppColors.text,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (subtitleParts.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        subtitleParts.join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppText.bodyXS,
                      ),
                    ],
                  ],
                ),
              ),
              if (durationText.isNotEmpty) ...[
                const SizedBox(width: 8),
                Text(durationText, style: AppText.bodyXS),
              ],
              const SizedBox(width: 4),
              IconButton(
                tooltip: context.tr('discover.add'),
                onPressed: isAdding ? null : () => _add(item),
                icon: isAdding
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          color: AppColors.accent,
                          strokeWidth: 1.5,
                        ),
                      )
                    : const Icon(
                        Icons.add_circle_outline_rounded,
                        color: AppColors.textSub,
                      ),
              ),
            ],
          ),
        );
      },
    );
  }
}
