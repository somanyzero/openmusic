import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/domain/entities/playlist_smart_cleanup.dart';
import 'package:owlsonic/layers/domain/repositories/playlist_archive_repository.dart';
import 'package:owlsonic/layers/domain/repositories/playlist_repository.dart';
import 'package:owlsonic/layers/presentation/shared/models/ui_error.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/cached_image.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/snackbars/custom_snack_bar.dart';

/// Dedicated system Archive screen (not a regular playlist).
/// Displays tracks archived during Smart Cleanup with source playlist,
/// reason badge, and one-tap Restore back into the original playlist.
class PlaylistArchiveScreen extends StatefulWidget {
  const PlaylistArchiveScreen({
    super.key,
    this.archiveRepository,
    this.playlistRepository,
  });

  final PlaylistArchiveRepository? archiveRepository;
  final PlaylistRepository? playlistRepository;

  @override
  State<PlaylistArchiveScreen> createState() => _PlaylistArchiveScreenState();
}

class _PlaylistArchiveScreenState extends State<PlaylistArchiveScreen> {
  PlaylistArchiveRepository get _archive =>
      widget.archiveRepository ?? getIt<PlaylistArchiveRepository>();
  PlaylistRepository get _playlists =>
      widget.playlistRepository ?? getIt<PlaylistRepository>();

  late Stream<List<ArchivedPlaylistTrack>> _stream;

  @override
  void initState() {
    super.initState();
    _stream = _archive.watchArchivedTracks();
  }

  @override
  void didUpdateWidget(covariant PlaylistArchiveScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.archiveRepository != widget.archiveRepository) {
      _stream = _archive.watchArchivedTracks();
    }
  }

  String _reasonLabel(BuildContext context, CleanupReason reason) =>
      switch (reason) {
        CleanupReason.duplicate => context.tr('smartCleanup.reasonDuplicate'),
        CleanupReason.skipped => context.tr('smartCleanup.reasonSkipped'),
        CleanupReason.forgotten => context.tr('smartCleanup.reasonForgotten'),
        CleanupReason.vibeMismatch => context.tr(
          'smartCleanup.reasonVibeMismatch',
        ),
        CleanupReason.broken => context.tr('smartCleanup.reasonBroken'),
      };

  Future<void> _restore(
    BuildContext context,
    ArchivedPlaylistTrack item,
  ) async {
    try {
      await _playlists.addTrackToPlaylist(item.playlistId, item.trackId);
      await _archive.deleteArchivedTrack(item.id);
      if (context.mounted) {
        CustomSnackBar.success(
          context,
          context.tr(
            'smartCleanup.restored',
            namedArgs: {'name': item.playlistName},
          ),
        );
      }
    } catch (error, stackTrace) {
      if (context.mounted) {
        CustomSnackBar.uiError(
          context,
          UiError.fromException(
            error,
            stackTrace,
            operation: 'playlist.archive_restore',
          ),
        );
      }
    }
  }

  Future<void> _deleteForever(
    BuildContext context,
    ArchivedPlaylistTrack item,
  ) async {
    try {
      await _archive.deleteArchivedTrack(item.id);
    } catch (error, stackTrace) {
      if (context.mounted) {
        CustomSnackBar.uiError(
          context,
          UiError.fromException(
            error,
            stackTrace,
            operation: 'playlist.archive_delete',
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        backgroundColor: AppColors.bg,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              context.tr('smartCleanup.archiveTitle'),
              style: GoogleFonts.outfit(
                fontSize: 20,
                fontWeight: FontWeight.w700,
                color: AppColors.text,
              ),
            ),
            Text(
              context.tr('smartCleanup.archiveSubtitle'),
              style: GoogleFonts.figtree(
                fontSize: 12,
                color: AppColors.textSub,
              ),
            ),
          ],
        ),
      ),
      body: StreamBuilder<List<ArchivedPlaylistTrack>>(
        stream: _stream,
        builder: (context, snapshot) {
          final items = snapshot.data ?? const <ArchivedPlaylistTrack>[];
          if (snapshot.connectionState == ConnectionState.waiting &&
              items.isEmpty) {
            return const Center(
              child: CircularProgressIndicator(color: AppColors.accent),
            );
          }
          if (items.isEmpty) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.inventory_2_outlined,
                      size: 56,
                      color: AppColors.muted2,
                    ),
                    const SizedBox(height: 14),
                    Text(
                      context.tr('smartCleanup.archiveEmpty'),
                      style: GoogleFonts.outfit(
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                        color: AppColors.textSub,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      context.tr('smartCleanup.archiveEmptySub'),
                      textAlign: TextAlign.center,
                      style: GoogleFonts.figtree(
                        fontSize: 13,
                        color: AppColors.muted,
                      ),
                    ),
                  ],
                ),
              ),
            );
          }

          return ListView.separated(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
            itemCount: items.length,
            separatorBuilder: (_, _) => const SizedBox(height: 8),
            itemBuilder: (context, index) {
              final item = items[index];
              final track = item.track;
              return Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: AppColors.surface,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: AppColors.border),
                ),
                child: Row(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: CachedImage(url: track?.imageUrl, size: 42),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            track?.title ?? item.trackId,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: GoogleFonts.figtree(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: AppColors.text,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Wrap(
                            spacing: 6,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                context.tr(
                                  'smartCleanup.fromPlaylist',
                                  namedArgs: {'name': item.playlistName},
                                ),
                                style: GoogleFonts.figtree(
                                  fontSize: 12,
                                  color: AppColors.textSub,
                                ),
                              ),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 7,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: AppColors.surface3,
                                  borderRadius: BorderRadius.circular(999),
                                ),
                                child: Text(
                                  _reasonLabel(context, item.reason),
                                  style: GoogleFonts.figtree(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w600,
                                    color: AppColors.textSub,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton(
                      onPressed: () => _restore(context, item),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: AppColors.text,
                        side: const BorderSide(color: AppColors.borderAct),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                      ),
                      child: Text(
                        context.tr('smartCleanup.restore'),
                        style: GoogleFonts.figtree(fontSize: 12),
                      ),
                    ),
                    IconButton(
                      tooltip: context.tr('smartCleanup.deleteForever'),
                      icon: const Icon(
                        Icons.close_rounded,
                        size: 18,
                        color: AppColors.muted,
                      ),
                      onPressed: () => _deleteForever(context, item),
                    ),
                  ],
                ),
              );
            },
          );
        },
      ),
    );
  }
}
