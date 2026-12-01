import 'package:owlsonic/layers/presentation/features/playlist/ui/widgets/sheets/add_to_playlist_sheet.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/core/utils/locale_keys_v2.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/repositories/owlsonic2_ports.dart';
import 'package:owlsonic/layers/presentation/shared/playback/shared_play.dart';

/// "Saved songs": the account's Library entries that have no audio of their
/// own (saved from a provider). They are shown as exactly that - saved, not
/// downloaded, not available offline - and play only from a verified OwlSonic
/// stream.
class ExternalLibrarySection extends StatelessWidget {
  const ExternalLibrarySection({super.key});

  @override
  Widget build(BuildContext context) {
    final repo = getIt<ExternalLibraryPort>();
    return ExternalLibraryList(
      items: repo.watch(),
      onPlay: (item) async {
        final result = await playSharedPlayable(context, playableOf(item));
        if (context.mounted) showSharedPlayResult(context, result);
      },
      onFavorite: (item, favorite) => repo.setFavorite(item.id, favorite),
      onRemove: (item) => repo.remove(item.id),
      onAddToPlaylist: (item) =>
          showAddExternalToPlaylistSheet(context, item.id),
    );
  }
}

SharedPlayable playableOf(ExternalItem item) => SharedPlayable(
  provider: item.provider,
  providerTrackId: item.providerTrackId,
  title: item.title,
  artists: [if (item.artistName != null) item.artistName!],
  album: item.albumTitle,
  duration: item.durationMs == null
      ? null
      : Duration(milliseconds: item.durationMs!),
  artworkUrl: item.artworkUrl,
);

/// Why a Library change failed, in the user's words.
String externalFailureKey(Object error) {
  if (error is OwlSonicApiException && error.isNetwork) {
    return LocaleKeysV2.libraryNeedsConnection;
  }
  if (error is ValidationFailure) {
    return LocaleKeysV2.libraryFeatureOff;
  }
  return LocaleKeysV2.libraryActionFailed;
}

String sourceLabel(BuildContext context, String provider) => switch (provider) {
  'youtube' => context.tr(LocaleKeysV2.librarySourceYoutube),
  'soundcloud' => context.tr(LocaleKeysV2.librarySourceSoundcloud),
  'spotify' => context.tr(LocaleKeysV2.librarySourceSpotify),
  _ => context.tr(
    LocaleKeysV2.librarySourceOther,
    namedArgs: {
      'provider': provider.isEmpty
          ? provider
          : provider[0].toUpperCase() + provider.substring(1),
    },
  ),
};

class ExternalLibraryList extends StatelessWidget {
  const ExternalLibraryList({
    super.key,
    required this.items,
    required this.onPlay,
    required this.onFavorite,
    required this.onRemove,
    this.onAddToPlaylist,
  });

  final Stream<List<ExternalItem>> items;
  final void Function(ExternalItem item)? onAddToPlaylist;
  final Future<void> Function(ExternalItem item) onPlay;
  final Future<void> Function(ExternalItem item, bool favorite) onFavorite;
  final Future<void> Function(ExternalItem item) onRemove;

  Future<void> _guard(
    BuildContext context,
    Future<void> Function() action,
  ) async {
    try {
      await action();
    } on Object catch (error) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.tr(externalFailureKey(error)))),
      );
    }
  }

  Future<void> _confirmRemove(BuildContext context, ExternalItem item) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.surface,
        shape: RoundedRectangleBorder(borderRadius: AppRadius.cardBR),
        title: Text(
          ctx.tr(LocaleKeysV2.libraryRemoveConfirmTitle),
          style: AppText.bodyL,
        ),
        content: Text(
          ctx.tr(LocaleKeysV2.libraryRemoveConfirmBody),
          style: AppText.bodyM,
        ),
        actions: [
          TextButton(
            key: const ValueKey('external-remove-cancel'),
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('common.cancel'), style: AppText.bodyM),
          ),
          TextButton(
            key: const ValueKey('external-remove-ok'),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.tr(LocaleKeysV2.libraryRemoveAction)),
          ),
        ],
      ),
    );
    if (ok == true && context.mounted) {
      await _guard(context, () => onRemove(item));
    }
  }

  @override
  Widget build(BuildContext context) => StreamBuilder<List<ExternalItem>>(
    stream: items,
    builder: (context, snapshot) {
      final list = [...?snapshot.data]
        ..sort((a, b) => b.addedAt.compareTo(a.addedAt));
      if (list.isEmpty) {
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Text(
              context.tr(LocaleKeysV2.librarySavedEmpty),
              key: const ValueKey('external-empty'),
              style: AppText.bodyM,
              textAlign: TextAlign.center,
            ),
          ),
        );
      }
      return ListView.builder(
        key: const ValueKey('external-list'),
        padding: const EdgeInsets.symmetric(vertical: 8),
        itemCount: list.length,
        itemBuilder: (context, index) {
          final item = list[index];
          return _ExternalRow(
            item: item,
            onPlay: () => _guard(context, () => onPlay(item)),
            onFavorite: () =>
                _guard(context, () => onFavorite(item, !item.favorite)),
            onRemove: () => _confirmRemove(context, item),
            onAddToPlaylist: onAddToPlaylist == null
                ? null
                : () => onAddToPlaylist!(item),
          );
        },
      );
    },
  );
}

class _ExternalRow extends StatelessWidget {
  const _ExternalRow({
    required this.item,
    required this.onPlay,
    required this.onFavorite,
    required this.onRemove,
    this.onAddToPlaylist,
  });

  final VoidCallback? onAddToPlaylist;
  final ExternalItem item;
  final VoidCallback onPlay;
  final VoidCallback onFavorite;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final subtitle = [
      if (item.artistName != null) item.artistName!,
      sourceLabel(context, item.provider),
    ].join(' · ');
    return InkWell(
      key: ValueKey('external-${item.id}'),
      onTap: onPlay,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
        child: Row(
          children: [
            const Icon(
              Icons.cloud_queue_rounded,
              size: 22,
              color: AppColors.muted,
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.bodyL,
                  ),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.bodyM.copyWith(fontSize: 12),
                  ),
                  Text(
                    '${context.tr(LocaleKeysV2.libraryMetadataOnly)} · '
                    '${context.tr(LocaleKeysV2.libraryNotOffline)}',
                    key: ValueKey('external-note-${item.id}'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.bodyM.copyWith(
                      fontSize: 11,
                      color: AppColors.muted,
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              key: ValueKey('external-fav-${item.id}'),
              tooltip: context.tr(
                item.favorite
                    ? LocaleKeysV2.libraryUnfavorite
                    : LocaleKeysV2.libraryFavorite,
              ),
              onPressed: onFavorite,
              icon: Icon(
                item.favorite
                    ? Icons.favorite_rounded
                    : Icons.favorite_border_rounded,
                size: 20,
              ),
            ),
            if (onAddToPlaylist != null)
              IconButton(
                key: ValueKey('external-playlist-${item.id}'),
                tooltip: context.tr('playlist.addToPlaylist'),
                onPressed: onAddToPlaylist,
                icon: const Icon(Icons.playlist_add_rounded, size: 22),
              ),
            IconButton(
              key: ValueKey('external-remove-${item.id}'),
              tooltip: context.tr(LocaleKeysV2.libraryRemove),
              onPressed: onRemove,
              icon: const Icon(Icons.delete_outline_rounded, size: 20),
            ),
          ],
        ),
      ),
    );
  }
}
