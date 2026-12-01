import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:owlsonic/layers/presentation/features/library/ui/external_library_section.dart'
    show externalFailureKey;
import 'package:owlsonic/layers/presentation/features/catalog/ui/catalog_playback.dart';
import 'package:owlsonic/core/utils/locale_keys_v2.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/domain/entities/catalog/catalog_models.dart';
import 'package:owlsonic/layers/domain/repositories/catalog_repository.dart';
import 'package:owlsonic/layers/domain/repositories/owlsonic2_ports.dart';
import 'package:owlsonic/layers/presentation/features/catalog/bloc/catalog_track_cubit.dart';
import 'package:owlsonic/layers/presentation/features/catalog/ui/catalog_search_screen.dart'
    show providerLabel;
import 'package:owlsonic/layers/presentation/shared/widgets/app_surface.dart';

/// A catalog recording with provider attribution. Play asks the server for
/// verified OwlSonic audio (nothing is saved or downloaded); Save adds the
/// recording's streaming-provider identity to the Library. Without those
/// services the screen stays metadata-only and says so.
class CatalogTrackScreen extends StatelessWidget {
  const CatalogTrackScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        backgroundColor: AppColors.bg,
        scrolledUnderElevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back, color: AppColors.textSub),
          onPressed: () =>
              context.canPop() ? context.pop() : context.goNamed('home'),
        ),
      ),
      body: SafeArea(
        child: BlocBuilder<CatalogTrackCubit, CatalogTrackState>(
          builder: (context, state) {
            final track = state.track;
            if (track == null) {
              if (state.failure != null) {
                return Center(
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          context.tr('catalog.failure.${state.failure!.name}'),
                          key: ValueKey(
                            'catalog-failure-${state.failure!.name}',
                          ),
                          style: AppText.bodyM,
                          textAlign: TextAlign.center,
                        ),
                        if (state.failure !=
                                CatalogFailureKind.accountRequired &&
                            state.failure != CatalogFailureKind.trackNotFound)
                          TextButton(
                            key: const ValueKey('catalog-track-retry'),
                            onPressed: context.read<CatalogTrackCubit>().load,
                            child: Text(context.tr('common.retry')),
                          ),
                      ],
                    ),
                  ),
                );
              }
              return const Center(
                child: CircularProgressIndicator(
                  color: AppColors.accent,
                  strokeWidth: 1.5,
                ),
              );
            }
            return _Details(track: track, failure: state.failure);
          },
        ),
      ),
    );
  }
}

class _Details extends StatelessWidget {
  const _Details({required this.track, this.failure});

  final CatalogTrack track;
  final CatalogFailureKind? failure;

  @override
  Widget build(BuildContext context) {
    final duration = track.duration;
    final meta = [
      if (track.album != null) track.album!.title,
      if (track.version.displayLabel != null) track.version.displayLabel!,
      if (duration != null)
        '${duration.inMinutes}:${(duration.inSeconds % 60).toString().padLeft(2, '0')}',
    ].join(' · ');
    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
      children: [
        Text(track.title, style: AppText.display2),
        if (track.artistLine.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(track.artistLine, style: AppText.bodyL),
        ],
        if (meta.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(meta, style: AppText.bodyS),
        ],
        const SizedBox(height: 20),
        _PlayAndSave(track: track),
        if (failure != null) ...[
          const SizedBox(height: 8),
          Text(
            context.tr('catalog.detailStale'),
            style: AppText.bodyXS.copyWith(color: AppColors.textSub),
          ),
        ],
        const SizedBox(height: 24),
        Text(context.tr('catalog.sources').toUpperCase(), style: AppText.label),
        const SizedBox(height: 10),
        if (track.sources.isEmpty)
          Text(context.tr('catalog.noSources'), style: AppText.bodyS),
        for (final source in track.sources)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: AppSurface(
              key: ValueKey('catalog-source-${source.provider}'),
              padding: const EdgeInsets.all(14),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      providerLabel(source.provider),
                      style: AppText.bodyM.copyWith(color: AppColors.text),
                    ),
                  ),
                  Text(_availability(context, source), style: AppText.bodyS),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

String _availability(BuildContext context, CatalogSource source) {
  const known = {'unknown', 'not_supported'};
  if (known.contains(source.availability)) {
    return context.tr('catalog.availability.${source.availability}');
  }
  return source.availability.replaceAll('_', ' ');
}

/// Play from a verified OwlSonic stream (no Library entry, no download) and
/// save the recording's streaming-provider identity to the Library. Both are
/// off where the 2.0 services are not available, and then say so.
class _PlayAndSave extends StatefulWidget {
  const _PlayAndSave({required this.track});

  final CatalogTrack track;

  @override
  State<_PlayAndSave> createState() => _PlayAndSaveState();
}

class _PlayAndSaveState extends State<_PlayAndSave> {
  bool _looking = false;

  bool get _playable =>
      widget.track.sources.isNotEmpty &&
      getIt.isRegistered<OwlSonic2ClientPort>();

  Future<void> _play() async {
    setState(() => _looking = true);
    CatalogPlayOutcome outcome = CatalogPlayOutcome.busy;
    try {
      outcome = await playCatalogTrack(context, widget.track);
    } finally {
      if (mounted) setState(() => _looking = false);
    }
    if (!mounted) return;
    final key = switch (outcome) {
      CatalogPlayOutcome.started => null,
      CatalogPlayOutcome.noStream => LocaleKeysV2.catalogPlayNoStream,
      CatalogPlayOutcome.busy => LocaleKeysV2.catalogPlayTempUnavailable,
      CatalogPlayOutcome.featureOff => LocaleKeysV2.homePlayFeatureOff,
    };
    if (key != null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(context.tr(key))));
    }
  }

  Future<void> _save() async {
    final source = saveableSource(widget.track)!;
    try {
      await getIt<ExternalLibraryPort>().save(
        provider: source.provider,
        providerTrackId: source.providerTrackId,
        title: widget.track.title,
        artistName: widget.track.artistLine.isEmpty
            ? null
            : widget.track.artistLine,
        albumTitle: widget.track.album?.title,
        durationMs: widget.track.durationMs,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.tr(LocaleKeysV2.homeSaved))),
      );
    } on Object catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.tr(externalFailureKey(error)))),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final canSave =
        saveableSource(widget.track) != null &&
        getIt.isRegistered<ExternalLibraryPort>() &&
        getIt<ExternalLibraryPort>().isAvailable;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton.icon(
              key: const ValueKey('catalog-play'),
              onPressed: _playable && !_looking ? _play : null,
              icon: _looking
                  ? const SizedBox.square(
                      dimension: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.play_arrow_rounded, size: 20),
              label: Text(
                context.tr(
                  _looking ? LocaleKeysV2.catalogPlayPlaying : 'catalog.play',
                ),
              ),
            ),
            OutlinedButton.icon(
              key: const ValueKey('catalog-save'),
              onPressed: canSave ? _save : null,
              icon: const Icon(Icons.bookmark_add_outlined, size: 18),
              label: Text(context.tr(LocaleKeysV2.homeSaveToLibrary)),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          context.tr(
            _playable
                ? LocaleKeysV2.catalogPlayPlayHint
                : 'catalog.notPlayable',
          ),
          key: ValueKey(
            _playable ? 'catalog-play-hint' : 'catalog-not-playable',
          ),
          style: AppText.bodyXS.copyWith(color: AppColors.textSub),
        ),
        if (saveableSource(widget.track) == null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              context.tr(LocaleKeysV2.catalogPlaySaveNoSource),
              key: const ValueKey('catalog-save-no-source'),
              style: AppText.bodyXS.copyWith(color: AppColors.textSub),
            ),
          ),
      ],
    );
  }
}
