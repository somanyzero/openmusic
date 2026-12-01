import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/layout/adaptive_presentation.dart';
import 'package:owlsonic/core/services/recommendation/similar_shared_service.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/core/utils/locale_keys_v2.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';

/// Puts [songs] in the ONE player queue right after the current song (queue
/// edits only; Wave's own state is not touched).
void queueSongsNext(PlayerBloc bloc, List<SimilarSong> songs) {
  if (songs.isEmpty) return;
  bloc.add(
    PlayerTracksQueuedNext([for (final s in songs) s.playable.toTrack()]),
  );
}

Future<void> showSimilarSongsSheet(
  BuildContext context, {
  required String seedAssetId,
}) {
  final bloc = context.read<PlayerBloc>();
  final messenger = ScaffoldMessenger.maybeOf(context);
  final addedText = context.tr(LocaleKeysV2.similarAdded);
  final service = getIt<SimilarSharedService>();
  final body = SimilarSongsView(
    load: () => service.find(seedAssetId),
    onQueueNext: (songs) {
      queueSongsNext(bloc, songs);
      messenger?.showSnackBar(SnackBar(content: Text(addedText)));
    },
  );
  return AdaptivePresentation.showPopover<void>(
    context,
    width: 380,
    maxHeight: 480,
    builder: (_) => body,
  );
}

class SimilarSongsView extends StatefulWidget {
  const SimilarSongsView({
    super.key,
    required this.load,
    required this.onQueueNext,
  });

  final Future<SimilarOutcome> Function() load;
  final void Function(List<SimilarSong> songs) onQueueNext;

  @override
  State<SimilarSongsView> createState() => _SimilarSongsViewState();
}

class _SimilarSongsViewState extends State<SimilarSongsView> {
  late Future<SimilarOutcome> _future = widget.load();

  @override
  Widget build(BuildContext context) => Material(
    type: MaterialType.transparency,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(20, 20, 20, 24),
      child: FutureBuilder<SimilarOutcome>(
        future: _future,
        builder: (context, snapshot) {
          final outcome = snapshot.hasError
              ? const SimilarFailed()
              : snapshot.data;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(context.tr(LocaleKeysV2.similarTitle), style: AppText.bodyL),
              const SizedBox(height: 12),
              if (outcome == null)
                Row(
                  key: const ValueKey('similar-loading'),
                  children: [
                    const SizedBox.square(
                      dimension: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(context.tr(LocaleKeysV2.similarLoading)),
                    ),
                  ],
                )
              else
                switch (outcome) {
                  SimilarFound(:final songs) => _list(context, songs),
                  SimilarSeedNotAnalyzed() => _note(
                    context,
                    'similar-not-analyzed',
                    LocaleKeysV2.similarNotAnalyzed,
                  ),
                  SimilarNone() => _note(
                    context,
                    'similar-none',
                    LocaleKeysV2.similarNone,
                  ),
                  SimilarSeedUnavailable() => _note(
                    context,
                    'similar-unavailable',
                    LocaleKeysV2.similarUnavailable,
                  ),
                  SimilarFailed() => Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _note(
                        context,
                        'similar-failed',
                        LocaleKeysV2.similarFailed,
                      ),
                      TextButton(
                        key: const ValueKey('similar-retry'),
                        onPressed: () =>
                            setState(() => _future = widget.load()),
                        child: Text(context.tr(LocaleKeysV2.homeRetry)),
                      ),
                    ],
                  ),
                },
            ],
          );
        },
      ),
    ),
  );

  Widget _note(BuildContext context, String key, String text) =>
      Text(context.tr(text), key: ValueKey(key), style: AppText.bodyM);

  Widget _list(BuildContext context, List<SimilarSong> songs) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 320),
        child: ListView(
          key: const ValueKey('similar-list'),
          shrinkWrap: true,
          children: [
            for (final s in songs)
              ListTile(
                key: ValueKey('similar-${s.playable.providerTrackId}'),
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: Text(
                  s.playable.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppText.bodyL.copyWith(fontSize: 14),
                ),
                subtitle: Text(
                  [
                    s.playable.artists.join(', '),
                    if (s.similarity != null)
                      context.tr(
                        LocaleKeysV2.similarMatch,
                        namedArgs: {
                          'percent':
                              '${(s.similarity!.clamp(0, 1) * 100).round()}',
                        },
                      ),
                  ].where((t) => t.isNotEmpty).join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
        ),
      ),
      const SizedBox(height: 12),
      FilledButton.icon(
        key: const ValueKey('similar-queue-next'),
        onPressed: () {
          widget.onQueueNext(songs);
          Navigator.of(context).maybePop();
        },
        icon: const Icon(Icons.playlist_play_rounded, size: 20),
        label: Text(context.tr(LocaleKeysV2.similarPlayThese)),
      ),
    ],
  );
}
