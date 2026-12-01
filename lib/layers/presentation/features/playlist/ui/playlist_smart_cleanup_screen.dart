import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/layout/adaptive_presentation.dart';
import 'package:owlsonic/core/layout/app_layout.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/domain/entities/playlist.dart';
import 'package:owlsonic/layers/domain/entities/playlist_smart_cleanup.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/repositories/playlist_archive_repository.dart';
import 'package:owlsonic/layers/domain/repositories/playlist_repository.dart';
import 'package:owlsonic/layers/domain/services/playlist_smart_cleanup_service.dart';
import 'package:owlsonic/layers/presentation/features/playlist/bloc/playlist/playlist_bloc.dart';
import 'package:owlsonic/layers/presentation/shared/models/ui_error.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/cached_image.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/snackbars/custom_snack_bar.dart';

/// Dedicated Smart Cleanup review screen with tailored cards per criterion:
/// - Duplicates: side-by-side comparison asking which copy to keep
/// - Frequently skipped: skip streak & avg skip timestamp
/// - Forgotten: age / days since last play
/// - Out of vibe: mood distance bar + quick "Move to playlist"
/// - Broken / unavailable: missing file or failed download
class PlaylistSmartCleanupScreen extends StatefulWidget {
  const PlaylistSmartCleanupScreen({
    super.key,
    required this.playlistId,
    this.cleanupService,
    this.playlistRepository,
    this.archiveRepository,
  });

  final String playlistId;
  final PlaylistSmartCleanupService? cleanupService;
  final PlaylistRepository? playlistRepository;
  final PlaylistArchiveRepository? archiveRepository;

  @override
  State<PlaylistSmartCleanupScreen> createState() =>
      _PlaylistSmartCleanupScreenState();
}

class _PlaylistSmartCleanupScreenState
    extends State<PlaylistSmartCleanupScreen> {
  PlaylistSmartCleanupService get _cleanup =>
      widget.cleanupService ?? getIt<PlaylistSmartCleanupService>();
  PlaylistRepository get _playlists =>
      widget.playlistRepository ?? getIt<PlaylistRepository>();
  PlaylistArchiveRepository get _archive =>
      widget.archiveRepository ?? getIt<PlaylistArchiveRepository>();

  bool _loading = true;
  bool _moveToArchive = true;
  Playlist? _playlist;
  PlaylistCleanupReport? _report;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  void _showFailure(Object error, StackTrace stackTrace, String operation) {
    if (!mounted) return;
    CustomSnackBar.uiError(
      context,
      UiError.fromException(error, stackTrace, operation: operation),
    );
  }

  Future<void> _reload() async {
    setState(() => _loading = true);
    try {
      final playlist = await _playlists.getPlaylistById(widget.playlistId);
      if (!mounted) return;
      if (playlist == null) {
        setState(() {
          _playlist = null;
          _report = null;
          _loading = false;
        });
        return;
      }
      final report = await _cleanup.analyze(playlist);
      if (!mounted) return;
      setState(() {
        _playlist = playlist;
        _report = report;
        _loading = false;
      });
    } catch (error, stackTrace) {
      if (!mounted) return;
      setState(() => _loading = false);
      _showFailure(error, stackTrace, 'playlist.smart_cleanup.load');
    }
  }

  Future<void> _removeOrArchive(
    Track track, {
    required CleanupReason reason,
    String? detail,
  }) async {
    final playlist = _playlist;
    if (playlist == null) return;
    ArchivedPlaylistTrack? archived;
    try {
      if (_moveToArchive) {
        archived = await _archive.archiveTrack(
          playlistId: playlist.id,
          playlistName: playlist.name,
          trackId: track.id,
          reason: reason,
          reasonDetail: detail,
        );
      }
      try {
        await _playlists.removeTrackFromPlaylist(
          playlist.id,
          track.id,
          expectedRevision: playlist.revision,
        );
      } catch (_) {
        if (archived != null) {
          try {
            await _archive.deleteArchivedTrack(archived.id);
          } catch (_) {}
        }
        rethrow;
      }
      await _reload();
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                _moveToArchive
                    ? 'smartCleanup.movedToArchive'
                    : 'smartCleanup.removedFromPlaylist',
                namedArgs: {'title': track.title},
              ),
            ),
            action: SnackBarAction(
              label: context.tr('smartCleanup.undo'),
              onPressed: () async {
                try {
                  await _playlists.addTrackToPlaylist(playlist.id, track.id);
                  if (archived != null) {
                    await _archive.deleteArchivedTrack(archived.id);
                  }
                  if (mounted) await _reload();
                } catch (error, stackTrace) {
                  _showFailure(
                    error,
                    stackTrace,
                    'playlist.smart_cleanup.undo',
                  );
                }
              },
            ),
          ),
        );
    } catch (error, stackTrace) {
      _showFailure(error, stackTrace, 'playlist.smart_cleanup.remove');
    }
  }

  Future<void> _keepDuplicateTrack(
    DuplicateCleanupGroup group,
    Track keepTrack,
  ) async {
    try {
      for (final track in group.tracks) {
        if (track.id == keepTrack.id) continue;
        final latest = await _playlists.getPlaylistById(widget.playlistId);
        if (latest == null) break;
        ArchivedPlaylistTrack? archived;
        if (_moveToArchive) {
          archived = await _archive.archiveTrack(
            playlistId: latest.id,
            playlistName: latest.name,
            trackId: track.id,
            reason: CleanupReason.duplicate,
            reasonDetail: keepTrack.title,
          );
        }
        try {
          await _playlists.removeTrackFromPlaylist(
            latest.id,
            track.id,
            expectedRevision: latest.revision,
          );
        } catch (_) {
          if (archived != null) {
            try {
              await _archive.deleteArchivedTrack(archived.id);
            } catch (_) {}
          }
          rethrow;
        }
      }
      await _reload();
    } catch (error, stackTrace) {
      _showFailure(error, stackTrace, 'playlist.smart_cleanup.dedupe');
    }
  }

  Future<void> _dismiss(String itemKey, CleanupReason reason) async {
    try {
      await _archive.dismissSuggestion(
        playlistId: widget.playlistId,
        itemKey: itemKey,
        reason: reason,
      );
      await _reload();
    } catch (error, stackTrace) {
      _showFailure(error, stackTrace, 'playlist.smart_cleanup.dismiss');
    }
  }

  Future<void> _moveToAnotherPlaylist(Track track) async {
    final playlist = _playlist;
    if (playlist == null) return;
    final state = context.read<PlaylistBloc?>()?.state;
    final others = state is PlaylistLoaded
        ? state.playlists.where((p) => p.id != playlist.id).toList()
        : const <PlaylistSummary>[];
    if (others.isEmpty) {
      CustomSnackBar.info(context, context.tr('smartCleanup.noOtherPlaylists'));
      return;
    }

    final target = await AdaptivePresentation.showPopover<PlaylistSummary>(
      context,
      width: 320,
      maxHeight: 400,
      builder: (sheetCtx) => Material(
        color: AppColors.sheetSurface,
        clipBehavior: Clip.antiAlias,
        child: SafeArea(
          top: false,
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.symmetric(vertical: 8),
            children: [
              for (final pl in others)
                ListTile(
                  dense: AppLayout.isDesktopPlatform,
                  leading: const Icon(
                    Icons.queue_music_rounded,
                    color: AppColors.textSub,
                  ),
                  title: Text(
                    pl.name,
                    style: GoogleFonts.figtree(color: AppColors.text),
                  ),
                  onTap: () => Navigator.of(sheetCtx).pop(pl),
                ),
            ],
          ),
        ),
      ),
    );
    if (target == null) return;
    try {
      await _playlists.addTrackToPlaylist(target.id, track.id);
      await _playlists.removeTrackFromPlaylist(
        playlist.id,
        track.id,
        expectedRevision: playlist.revision,
      );
      await _reload();
    } catch (error, stackTrace) {
      _showFailure(error, stackTrace, 'playlist.smart_cleanup.move');
    }
  }

  static String _formatMs(int ms) {
    final totalSec = ms ~/ 1000;
    final m = totalSec ~/ 60;
    final s = (totalSec % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final report = _report;
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        backgroundColor: AppColors.bg,
        title: Text(
          context.tr('smartCleanup.title'),
          style: GoogleFonts.outfit(
            fontSize: 20,
            fontWeight: FontWeight.w700,
            color: AppColors.text,
          ),
        ),
      ),
      body: _loading
          ? const Center(
              child: CircularProgressIndicator(color: AppColors.accent),
            )
          : report == null || report.isEmpty
          ? _EmptyCleanupView(
              title: context.tr('smartCleanup.emptyTitle'),
              subtitle: context.tr('smartCleanup.emptySubtitle'),
            )
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
              children: [
                _ArchiveModeBanner(
                  moveToArchive: _moveToArchive,
                  onChanged: (v) => setState(() => _moveToArchive = v),
                ),
                const SizedBox(height: 16),
                if (report.duplicates.isNotEmpty) ...[
                  _SectionHeader(
                    icon: Icons.copy_all_rounded,
                    title: context.tr('smartCleanup.sectionDuplicates'),
                    count: report.duplicates.length,
                  ),
                  const SizedBox(height: 8),
                  for (final group in report.duplicates)
                    _DuplicateGroupCard(
                      group: group,
                      onKeepTrack: (track) => _keepDuplicateTrack(group, track),
                      onKeepBoth: () =>
                          _dismiss(group.groupKey, CleanupReason.duplicate),
                    ),
                  const SizedBox(height: 16),
                ],
                if (report.skipped.isNotEmpty) ...[
                  _SectionHeader(
                    icon: Icons.skip_next_rounded,
                    title: context.tr('smartCleanup.sectionSkipped'),
                    count: report.skipped.length,
                  ),
                  const SizedBox(height: 8),
                  for (final item in report.skipped)
                    _ReasonTrackCard(
                      track: item.track,
                      detail: context.tr(
                        'smartCleanup.skippedDetail',
                        namedArgs: {
                          'count': '${item.consecutiveSkips}',
                          'time': _formatMs(item.averageSkipPositionMs),
                        },
                      ),
                      accentColor: const Color(0xFFFF8C42),
                      moveToArchive: _moveToArchive,
                      onPrimary: () => _removeOrArchive(
                        item.track,
                        reason: CleanupReason.skipped,
                        detail: '${item.consecutiveSkips}x',
                      ),
                      onKeep: () =>
                          _dismiss(item.track.id, CleanupReason.skipped),
                    ),
                  const SizedBox(height: 16),
                ],
                if (report.forgotten.isNotEmpty) ...[
                  _SectionHeader(
                    icon: Icons.hourglass_empty_rounded,
                    title: context.tr('smartCleanup.sectionForgotten'),
                    count: report.forgotten.length,
                  ),
                  const SizedBox(height: 8),
                  for (final item in report.forgotten)
                    _ReasonTrackCard(
                      track: item.track,
                      detail: context.tr(
                        item.neverPlayed
                            ? 'smartCleanup.forgottenNever'
                            : 'smartCleanup.forgottenAgo',
                        namedArgs: {'days': '${item.daysSinceLastPlay}'},
                      ),
                      accentColor: AppColors.textSub,
                      moveToArchive: _moveToArchive,
                      onPrimary: () => _removeOrArchive(
                        item.track,
                        reason: CleanupReason.forgotten,
                        detail: '${item.daysSinceLastPlay}d',
                      ),
                      onKeep: () =>
                          _dismiss(item.track.id, CleanupReason.forgotten),
                    ),
                  const SizedBox(height: 16),
                ],
                if (report.vibeMismatches.isNotEmpty) ...[
                  _SectionHeader(
                    icon: Icons.waves_rounded,
                    title: context.tr('smartCleanup.sectionVibe'),
                    count: report.vibeMismatches.length,
                  ),
                  const SizedBox(height: 8),
                  for (final item in report.vibeMismatches)
                    _ReasonTrackCard(
                      track: item.track,
                      detail: context.tr(
                        'smartCleanup.vibeDetail',
                        namedArgs: {
                          'distance': item.distanceFromCentroid.toStringAsFixed(
                            2,
                          ),
                        },
                      ),
                      accentColor: const Color(0xFFA78BFA),
                      moveToArchive: _moveToArchive,
                      extraActionLabel: context.tr('smartCleanup.vibeMove'),
                      onExtraAction: () => _moveToAnotherPlaylist(item.track),
                      onPrimary: () => _removeOrArchive(
                        item.track,
                        reason: CleanupReason.vibeMismatch,
                        detail: item.distanceFromCentroid.toStringAsFixed(2),
                      ),
                      onKeep: () =>
                          _dismiss(item.track.id, CleanupReason.vibeMismatch),
                    ),
                  const SizedBox(height: 16),
                ],
                if (report.broken.isNotEmpty) ...[
                  _SectionHeader(
                    icon: Icons.broken_image_outlined,
                    title: context.tr('smartCleanup.sectionBroken'),
                    count: report.broken.length,
                  ),
                  const SizedBox(height: 8),
                  for (final item in report.broken)
                    _ReasonTrackCard(
                      track: item.track,
                      detail: context.tr(
                        item.missingFile
                            ? 'smartCleanup.brokenMissing'
                            : 'smartCleanup.brokenDownload',
                      ),
                      accentColor: AppColors.error,
                      moveToArchive: _moveToArchive,
                      onPrimary: () => _removeOrArchive(
                        item.track,
                        reason: CleanupReason.broken,
                      ),
                      onKeep: () =>
                          _dismiss(item.track.id, CleanupReason.broken),
                    ),
                ],
              ],
            ),
    );
  }
}

class _ArchiveModeBanner extends StatelessWidget {
  const _ArchiveModeBanner({
    required this.moveToArchive,
    required this.onChanged,
  });

  final bool moveToArchive;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.border),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.inventory_2_outlined,
            size: 18,
            color: AppColors.textSub,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              context.tr(
                moveToArchive
                    ? 'smartCleanup.modeArchive'
                    : 'smartCleanup.modeRemove',
              ),
              style: GoogleFonts.figtree(
                fontSize: 13,
                fontWeight: FontWeight.w500,
                color: AppColors.text,
              ),
            ),
          ),
          Switch(
            value: moveToArchive,
            activeThumbColor: AppColors.accent,
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({
    required this.icon,
    required this.title,
    required this.count,
  });

  final IconData icon;
  final String title;
  final int count;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 16, color: AppColors.textSub),
        const SizedBox(width: 8),
        Text(
          title,
          style: GoogleFonts.outfit(
            fontSize: 15,
            fontWeight: FontWeight.w600,
            color: AppColors.text,
          ),
        ),
        const SizedBox(width: 6),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
          decoration: BoxDecoration(
            color: AppColors.surface3,
            borderRadius: BorderRadius.circular(999),
          ),
          child: Text(
            '$count',
            style: GoogleFonts.figtree(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: AppColors.textSub,
            ),
          ),
        ),
      ],
    );
  }
}

class _DuplicateGroupCard extends StatelessWidget {
  const _DuplicateGroupCard({
    required this.group,
    required this.onKeepTrack,
    required this.onKeepBoth,
  });

  final DuplicateCleanupGroup group;
  final ValueChanged<Track> onKeepTrack;
  final VoidCallback onKeepBoth;

  static String _fmt(Duration d) =>
      '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.borderAct),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            context.tr('smartCleanup.duplicatePrompt'),
            style: GoogleFonts.figtree(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: AppColors.textSub,
            ),
          ),
          const SizedBox(height: 10),
          for (final track in group.tracks) ...[
            Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: AppColors.surface2,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: track.id == group.recommendedKeepTrackId
                      ? AppColors.accent.withValues(alpha: 0.35)
                      : AppColors.border,
                ),
              ),
              child: Row(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: CachedImage(url: track.imageUrl, size: 38),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                track.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: GoogleFonts.figtree(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: AppColors.text,
                                ),
                              ),
                            ),
                            if (track.id == group.recommendedKeepTrackId) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: AppColors.successBg,
                                  borderRadius: BorderRadius.circular(999),
                                ),
                                child: Text(
                                  context.tr('smartCleanup.recommended'),
                                  style: GoogleFonts.figtree(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w600,
                                    color: AppColors.success,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${_fmt(track.duration)} · '
                          '${track.filePath != null ? context.tr('smartCleanup.localCopy') : context.tr('smartCleanup.cloudCopy')} · '
                          '${context.tr('smartCleanup.playsCount', namedArgs: {'count': '${group.playCounts[track.id] ?? 0}'})}',
                          style: GoogleFonts.figtree(
                            fontSize: 11,
                            color: AppColors.textSub,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: () => onKeepTrack(track),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppColors.text,
                      side: const BorderSide(color: AppColors.borderAct),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                    ),
                    child: Text(
                      context.tr('smartCleanup.keepThis'),
                      style: GoogleFonts.figtree(fontSize: 12),
                    ),
                  ),
                ],
              ),
            ),
          ],
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              onPressed: onKeepBoth,
              child: Text(
                context.tr('smartCleanup.keepBoth'),
                style: GoogleFonts.figtree(
                  fontSize: 12,
                  color: AppColors.textSub,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ReasonTrackCard extends StatelessWidget {
  const _ReasonTrackCard({
    required this.track,
    required this.detail,
    required this.accentColor,
    required this.moveToArchive,
    required this.onPrimary,
    required this.onKeep,
    this.extraActionLabel,
    this.onExtraAction,
  });

  final Track track;
  final String detail;
  final Color accentColor;
  final bool moveToArchive;
  final VoidCallback onPrimary;
  final VoidCallback onKeep;
  final String? extraActionLabel;
  final VoidCallback? onExtraAction;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: CachedImage(url: track.imageUrl, size: 42),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      track.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: GoogleFonts.figtree(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: AppColors.text,
                      ),
                    ),
                    Text(
                      track.artists.map((a) => a.name).join(', '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: GoogleFonts.figtree(
                        fontSize: 12,
                        color: AppColors.textSub,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      detail,
                      style: GoogleFonts.figtree(
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                        color: accentColor,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: onKeep,
                child: Text(
                  context.tr('smartCleanup.keepAction'),
                  style: GoogleFonts.figtree(
                    fontSize: 12,
                    color: AppColors.textSub,
                  ),
                ),
              ),
              if (extraActionLabel != null && onExtraAction != null) ...[
                const SizedBox(width: 6),
                OutlinedButton(
                  onPressed: onExtraAction,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppColors.text,
                    side: const BorderSide(color: AppColors.borderAct),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                  ),
                  child: Text(
                    extraActionLabel!,
                    style: GoogleFonts.figtree(fontSize: 12),
                  ),
                ),
              ],
              const SizedBox(width: 6),
              FilledButton(
                onPressed: onPrimary,
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.surface3,
                  foregroundColor: AppColors.text,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                ),
                child: Text(
                  context.tr(
                    moveToArchive
                        ? 'smartCleanup.archiveAction'
                        : 'smartCleanup.removeAction',
                  ),
                  style: GoogleFonts.figtree(fontSize: 12),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _EmptyCleanupView extends StatelessWidget {
  const _EmptyCleanupView({required this.title, required this.subtitle});

  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.verified_outlined,
              size: 56,
              color: AppColors.success,
            ),
            const SizedBox(height: 14),
            Text(
              title,
              style: GoogleFonts.outfit(
                fontSize: 18,
                fontWeight: FontWeight.w600,
                color: AppColors.text,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: GoogleFonts.figtree(
                fontSize: 13,
                color: AppColors.textSub,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
