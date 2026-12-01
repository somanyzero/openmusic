import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/services/cloud/account_track_service.dart';
import 'package:owlsonic/core/services/playback/availability_lookup.dart';
import 'package:owlsonic/core/services/playback/search_preview_launcher.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/core/utils/locale_keys_v2.dart';
import 'package:owlsonic/layers/domain/entities/download_track_task.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/presentation/features/library/ui/external_library_section.dart'
    show sourceLabel;
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/features/track/bloc/track/track_bloc.dart';
import 'package:owlsonic/layers/presentation/shared/blocs/download_status/download_status_cubit.dart';
import 'package:owlsonic/layers/presentation/shared/models/ui_error.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/snackbars/custom_snack_bar.dart';

/// The song's OWN provider identity, or null when it has none the server could
/// know (a local file). A Spotify search result is the Spotify song, never the
/// YouTube upload it may later be matched to.
({String provider, String id})? providerIdentityOf(TrackPreview preview) =>
    switch (preview.source) {
      SourceType.youtube => (provider: 'youtube', id: preview.id),
      SourceType.soundcloud => (provider: 'soundcloud', id: preview.id),
      SourceType.spotify => (provider: 'spotify', id: preview.id),
      SourceType.localFile || SourceType.owlsonic || SourceType.unknown => null,
    };

int _globalPreviewPlayGeneration = 0;

/// Unified row actions for a provider search result:
/// - `▶` Play: streams immediately without saving or downloading.
/// - `+` Add to Library: adds the track to the user's OwlSonic cloud account
///   (`0 MB` kept on local disk; zero-upload when already in server pool).
/// - `⬇` Download: downloads an offline `.m4a` copy onto this device AND syncs
///   it to the user's cloud account.
class PreviewQuickActions extends StatefulWidget {
  const PreviewQuickActions({
    super.key,
    required this.preview,
    this.onImport,
    this.accountService,
  });

  final TrackPreview preview;
  final VoidCallback? onImport;
  final AccountTrackService? accountService;

  @override
  State<PreviewQuickActions> createState() => _PreviewQuickActionsState();
}

Future<bool> playPreviewWithoutSaving(
  BuildContext context,
  TrackPreview preview, {
  VoidCallback? onImport,
}) async {
  final generation = ++_globalPreviewPlayGeneration;
  SearchPreviewLaunch result = const SearchPreviewLaunch(null, null);
  try {
    if (getIt.isRegistered<SearchPreviewLauncher>()) {
      result = await getIt<SearchPreviewLauncher>().prepare(preview);
    }
  } on Object {
    result = const SearchPreviewLaunch(null, null);
  }
  if (!context.mounted || generation != _globalPreviewPlayGeneration) {
    return false;
  }

  final track = result.track;
  if (track == null) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(context.tr('search.noDirectStream')),
        action: onImport == null
            ? null
            : SnackBarAction(
                label: context.tr('library.downloadOffline'),
                onPressed: onImport,
              ),
      ),
    );
    return false;
  }

  context.read<PlayerBloc>().add(PlayerQueueSet([track], startTrack: track));
  if (result.source != null &&
      result.source != 'local' &&
      result.source != 'OwlSonic') {
    final providerDisplay = sourceLabel(context, result.source!);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          context.tr(
            'search.playingVia',
            namedArgs: {'source': providerDisplay},
          ),
        ),
      ),
    );
  }
  return true;
}

class _PreviewQuickActionsState extends State<PreviewQuickActions> {
  bool _preparingPlay = false;

  AccountTrackService? get _service =>
      widget.accountService ??
      (getIt.isRegistered<AccountTrackService>()
          ? getIt<AccountTrackService>()
          : null);

  Future<void> _onPlayPressed() async {
    if (_preparingPlay) return;
    setState(() => _preparingPlay = true);
    try {
      await playPreviewWithoutSaving(
        context,
        widget.preview,
        onImport: widget.onImport,
      );
    } finally {
      if (mounted) setState(() => _preparingPlay = false);
    }
  }

  Future<void> _onAddToAccount(AccountTrackService service) async {
    try {
      final outcome = await service.addToAccount(widget.preview);
      if (!mounted) return;
      if (outcome == AccountAddOutcome.alreadyInLibrary) return;
      CustomSnackBar.success(
        context,
        context.tr(
          'library.addedToAccountToast',
          namedArgs: {'title': widget.preview.title},
        ),
      );
    } on Object catch (error, stackTrace) {
      if (!mounted) return;
      CustomSnackBar.uiError(
        context,
        UiError.fromException(
          error,
          stackTrace,
          operation: 'preview.add_to_account',
        ),
      );
    }
  }

  Future<void> _onDownload(AccountTrackService? service) async {
    if (service == null) {
      widget.onImport?.call();
      return;
    }
    try {
      CustomSnackBar.info(
        context,
        context.tr(
          'library.downloadingToast',
          namedArgs: {'title': widget.preview.title},
        ),
      );
      await service.downloadToDevice(widget.preview);
    } on Object catch (error, stackTrace) {
      if (!mounted) return;
      CustomSnackBar.uiError(
        context,
        UiError.fromException(
          error,
          stackTrace,
          operation: 'preview.download_to_device',
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final identity = providerIdentityOf(widget.preview);
    if (identity == null) {
      return const SizedBox.shrink();
    }
    final service = _service;
    final trackBloc = context.watch<TrackBloc?>();
    final tracks = switch (trackBloc?.state) {
      TrackLoaded(:final tracks) => tracks,
      _ => const <Track>[],
    };
    final downloadCubit = context.watch<DownloadStatusCubit?>();
    final downloadTasks =
        downloadCubit?.state ?? const <String, DownloadTrackTask>{};

    final matched = AccountTrackService.findLibraryMatch(
      tracks,
      widget.preview,
    );
    final inLibrary = matched != null;
    final hasLocalFile =
        matched != null && AccountTrackService.hasLocalFile(matched);
    final activeTask = matched == null ? null : downloadTasks[matched.id];
    final taskDownloading =
        activeTask != null &&
        (activeTask.status == DownloadStatus.queued ||
            activeTask.status == DownloadStatus.downloading);

    if (service == null) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _buildPlayButton(context),
          if (widget.onImport != null)
            IconButton(
              key: ValueKey('preview-download-${widget.preview.id}'),
              tooltip: context.tr('library.downloadOffline'),
              icon: Icon(
                hasLocalFile
                    ? Icons.download_done_rounded
                    : Icons.download_outlined,
                size: 20,
                color: hasLocalFile ? AppColors.accent : AppColors.textSub,
              ),
              onPressed: hasLocalFile ? null : widget.onImport,
            ),
        ],
      );
    }

    return ValueListenableBuilder<Map<String, AccountTrackOp>>(
      valueListenable: service.operations,
      builder: (context, ops, _) {
        final op = ops[AccountTrackService.previewKey(widget.preview)];
        final cloudDownloading =
            matched != null &&
            ops[AccountTrackService.cloudTrackOpKey(matched.id)] ==
                AccountTrackOp.downloadingOffline;
        final isAdding = op == AccountTrackOp.addingToAccount;
        final isDownloading =
            op == AccountTrackOp.downloadingOffline ||
            cloudDownloading ||
            taskDownloading;

        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _buildPlayButton(context),
            IconButton(
              key: ValueKey('preview-add-account-${widget.preview.id}'),
              tooltip: context.tr(
                inLibrary ? 'library.inLibrary' : 'library.addToAccount',
              ),
              icon: isAdding
                  ? const SizedBox(
                      width: 15,
                      height: 15,
                      child: CircularProgressIndicator(
                        strokeWidth: 1.8,
                        color: AppColors.accent,
                      ),
                    )
                  : Icon(
                      inLibrary
                          ? Icons.check_circle_rounded
                          : Icons.add_circle_outline_rounded,
                      size: 20,
                      color: inLibrary ? AppColors.accent : AppColors.textSub,
                    ),
              onPressed: isAdding || inLibrary
                  ? null
                  : () => _onAddToAccount(service),
            ),
            IconButton(
              key: ValueKey('preview-download-${widget.preview.id}'),
              tooltip: context.tr(
                hasLocalFile
                    ? 'library.downloadedOffline'
                    : 'library.downloadOffline',
              ),
              icon: isDownloading
                  ? const SizedBox(
                      width: 15,
                      height: 15,
                      child: CircularProgressIndicator(
                        strokeWidth: 1.8,
                        color: AppColors.accent,
                      ),
                    )
                  : Icon(
                      hasLocalFile
                          ? Icons.download_done_rounded
                          : Icons.download_outlined,
                      size: 20,
                      color: hasLocalFile
                          ? AppColors.accent
                          : AppColors.textSub,
                    ),
              onPressed: isDownloading || hasLocalFile
                  ? null
                  : () => _onDownload(service),
            ),
          ],
        );
      },
    );
  }

  Widget _buildPlayButton(BuildContext context) {
    return IconButton(
      key: ValueKey('preview-play-${widget.preview.id}'),
      tooltip: context.tr(LocaleKeysV2.homePlay),
      icon: _preparingPlay
          ? const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(
                strokeWidth: 1.8,
                color: AppColors.accent,
              ),
            )
          : const Icon(Icons.play_arrow_rounded, size: 22),
      onPressed: _preparingPlay ? null : _onPlayPressed,
    );
  }
}

/// "YouTube", "SoundCloud", "Spotify" plus "On OwlSonic" when the server said
/// the song has verified audio (a positive answer only; never "not available").
class PreviewSourceLine extends StatefulWidget {
  const PreviewSourceLine({super.key, required this.preview, this.lookup});

  final TrackPreview preview;
  final AvailabilityLookup? lookup;

  @override
  State<PreviewSourceLine> createState() => _PreviewSourceLineState();
}

class _PreviewSourceLineState extends State<PreviewSourceLine> {
  AvailabilityLookup? get _lookup =>
      widget.lookup ??
      (getIt.isRegistered<AvailabilityLookup>()
          ? getIt<AvailabilityLookup>()
          : null);

  @override
  void initState() {
    super.initState();
    _requestAvailability();
  }

  @override
  void didUpdateWidget(covariant PreviewSourceLine oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.lookup != widget.lookup ||
        oldWidget.preview.source != widget.preview.source ||
        oldWidget.preview.id != widget.preview.id) {
      _requestAvailability();
    }
  }

  void _requestAvailability() {
    final id = providerIdentityOf(widget.preview);
    final lookup = _lookup;
    if (id != null && lookup != null) {
      lookup.request(id.provider, id.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final provider = switch (widget.preview.source) {
      SourceType.youtube => context.tr(LocaleKeysV2.librarySourceYoutube),
      SourceType.soundcloud => context.tr(LocaleKeysV2.librarySourceSoundcloud),
      SourceType.spotify => context.tr(LocaleKeysV2.librarySourceSpotify),
      SourceType.localFile || SourceType.owlsonic || SourceType.unknown => null,
    };
    if (provider == null) return const SizedBox.shrink();
    final id = providerIdentityOf(widget.preview);
    final lookup = _lookup;
    if (id == null || lookup == null) {
      return Text(
        provider,
        style: AppText.bodyXS.copyWith(color: AppColors.muted),
      );
    }
    final key = AvailabilityLookup.keyOf(id.provider, id.id);
    return ValueListenableBuilder<Set<String>>(
      valueListenable: lookup.available,
      builder: (context, availableSet, _) {
        final onOwlSonic = availableSet.contains(key);
        final text = onOwlSonic
            ? '$provider · ${context.tr(LocaleKeysV2.homeSharedBadge)}'
            : provider;
        return Text(
          text,
          style: AppText.bodyXS.copyWith(
            color: onOwlSonic ? AppColors.textSub : AppColors.muted,
          ),
        );
      },
    );
  }
}
