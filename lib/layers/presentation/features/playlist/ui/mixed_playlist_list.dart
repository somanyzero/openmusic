import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/core/utils/locale_keys_v2.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/repositories/owlsonic2_ports.dart';
import 'package:owlsonic/layers/presentation/features/library/ui/external_library_section.dart'
    show externalFailureKey, playableOf, sourceLabel;
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/features/track/bloc/track/track_bloc.dart';
import 'package:owlsonic/layers/presentation/shared/playback/shared_play.dart';

/// A playlist that holds saved songs next to Library tracks. Shown instead of
/// the track-only list, so the order the user sees is the server's order of
/// ALL entries; duplicates are separate rows; a saved song that left the
/// Library stays as an "unavailable" row until the user removes it.
class MixedPlaylistGate extends StatelessWidget {
  const MixedPlaylistGate({
    super.key,
    required this.playlistId,
    required this.fallback,
    this.onAddTrack,
  });

  final String playlistId;

  /// The ordinary track list, for playlists without saved songs.
  final Widget fallback;
  final VoidCallback? onAddTrack;

  @override
  Widget build(BuildContext context) {
    if (!getIt.isRegistered<MixedPlaylistPort>()) return fallback;
    final service = getIt<MixedPlaylistPort>();
    return StreamBuilder<List<MixedPlaylistEntry>>(
      stream: service.watch(playlistId),
      builder: (context, snapshot) {
        final entries = snapshot.data ?? const <MixedPlaylistEntry>[];
        if (!entries.any((e) => e.ref.isExternal)) return fallback;
        return MixedPlaylistList(
          entries: entries,
          tracksOf: () {
            final state = context.watch<TrackBloc>().state;
            return state is TrackLoaded ? state.tracks : const <Track>[];
          }(),
          onReorder: (ids) => service.reorder(playlistId, ids),
          onRemove: (itemId) => service.removeEntry(playlistId, itemId),
          onAddTrack: onAddTrack,
          onPlayTrack: (track, queue) => context.read<PlayerBloc>().add(
            PlayerQueueSet(queue, startTrack: track),
          ),
          onPlayExternal: (item) async {
            final result = await playSharedPlayable(context, playableOf(item));
            if (context.mounted) showSharedPlayResult(context, result);
          },
        );
      },
    );
  }
}

class MixedPlaylistList extends StatelessWidget {
  const MixedPlaylistList({
    super.key,
    required this.entries,
    required this.tracksOf,
    required this.onReorder,
    required this.onRemove,
    required this.onPlayTrack,
    required this.onPlayExternal,
    this.onAddTrack,
  });

  final List<MixedPlaylistEntry> entries;
  final List<Track> tracksOf;
  final Future<void> Function(List<String> orderedItemIds) onReorder;
  final Future<void> Function(String itemId) onRemove;
  final void Function(Track track, List<Track> queue) onPlayTrack;
  final Future<void> Function(ExternalItem item) onPlayExternal;
  final VoidCallback? onAddTrack;

  Future<void> _run(
    BuildContext context,
    Future<void> Function() action,
    String failureKey,
  ) async {
    try {
      await action();
    } on Object catch (error) {
      if (!context.mounted) return;
      final key = externalFailureKey(error);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            context.tr(
              key == LocaleKeysV2.libraryActionFailed ? failureKey : key,
            ),
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final byId = {for (final t in tracksOf) t.id: t};
    final playable = <Track>[];
    for (final e in entries) {
      if (!e.ref.isExternal) {
        final t = byId[e.ref.trackId];
        if (t != null && t.isReadyToPlay) playable.add(t);
      }
    }
    final seen = <String, int>{};
    for (final e in entries) {
      final key = e.ref.trackId ?? e.ref.externalItemId!;
      seen[key] = (seen[key] ?? 0) + 1;
    }
    return Column(
      key: const ValueKey('mixed-playlist'),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 8, 24, 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  context.tr(LocaleKeysV2.playlistMixedTitle).toUpperCase(),
                  style: AppText.label,
                ),
              ),
              if (onAddTrack != null)
                TextButton.icon(
                  onPressed: onAddTrack,
                  icon: const Icon(Icons.add_rounded, size: 18),
                  label: Text(context.tr('playlist.addTrack')),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(
              context.tr(LocaleKeysV2.playlistDragHint),
              style: AppText.bodyM.copyWith(fontSize: 12),
            ),
          ),
        ),
        Expanded(
          child: ReorderableListView.builder(
            key: const ValueKey('mixed-playlist-list'),
            buildDefaultDragHandles: false,
            itemCount: entries.length,
            proxyDecorator: (child, index, animation) =>
                Material(color: Colors.transparent, child: child),
            onReorderItem: (oldIndex, newIndex) {
              final ids = [for (final e in entries) e.ref.itemId];
              ids.insert(newIndex, ids.removeAt(oldIndex));
              _run(
                context,
                () => onReorder(ids),
                LocaleKeysV2.playlistReorderFailed,
              );
            },
            itemBuilder: (context, index) {
              final entry = entries[index];
              final id = entry.ref.itemId;
              final track = entry.ref.isExternal
                  ? null
                  : byId[entry.ref.trackId];
              final external = entry.external;
              final title = track?.title ?? external?.title ?? '';
              final subtitle = track != null
                  ? track.artists.map((a) => a.name).join(', ')
                  : external == null
                  ? context.tr(LocaleKeysV2.playlistUnavailable)
                  : [
                      if (external.artistName != null) external.artistName!,
                      sourceLabel(context, external.provider),
                    ].join(' · ');
              final duplicate =
                  (seen[entry.ref.trackId ?? entry.ref.externalItemId!] ?? 1) >
                  1;
              final unavailable =
                  entry.isUnavailable ||
                  (!entry.ref.isExternal &&
                      (track == null || !track.isReadyToPlay));
              return Opacity(
                key: ValueKey(id),
                opacity: unavailable ? .5 : 1,
                child: InkWell(
                  key: ValueKey('mixed-entry-$id'),
                  onTap: unavailable
                      ? null
                      : track != null
                      ? () => onPlayTrack(track, playable)
                      : () => _run(
                          context,
                          () => onPlayExternal(external!),
                          LocaleKeysV2.libraryActionFailed,
                        ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 24,
                      vertical: 8,
                    ),
                    child: Row(
                      children: [
                        Icon(
                          track != null
                              ? Icons.music_note_rounded
                              : Icons.cloud_queue_rounded,
                          size: 20,
                          color: AppColors.muted,
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                unavailable && title.isEmpty
                                    ? context.tr(
                                        LocaleKeysV2.playlistUnavailable,
                                      )
                                    : title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: AppText.bodyL,
                              ),
                              Text(
                                subtitle,
                                key: ValueKey('mixed-sub-$id'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: AppText.bodyM.copyWith(fontSize: 12),
                              ),
                              if (external != null)
                                Text(
                                  context.tr(LocaleKeysV2.playlistSavedNote),
                                  style: AppText.bodyM.copyWith(
                                    fontSize: 11,
                                    color: AppColors.muted,
                                  ),
                                ),
                              if (duplicate)
                                Text(
                                  context.tr(
                                    LocaleKeysV2.playlistDuplicateNote,
                                  ),
                                  style: AppText.bodyM.copyWith(
                                    fontSize: 11,
                                    color: AppColors.muted,
                                  ),
                                ),
                            ],
                          ),
                        ),
                        IconButton(
                          key: ValueKey('mixed-remove-$id'),
                          tooltip: context.tr(LocaleKeysV2.playlistRemoveEntry),
                          onPressed: () => _run(
                            context,
                            () => onRemove(id),
                            LocaleKeysV2.playlistRemoveFailed,
                          ),
                          icon: const Icon(
                            Icons.remove_circle_outline,
                            size: 20,
                          ),
                        ),
                        ReorderableDragStartListener(
                          index: index,
                          child: const Icon(
                            Icons.drag_handle_rounded,
                            color: AppColors.muted,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}
