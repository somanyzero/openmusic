import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:owlsonic/core/app_router/app_router_names.dart';
import 'package:owlsonic/core/layout/app_layout.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/domain/entities/playlist.dart';
import 'package:owlsonic/layers/presentation/features/playlist/bloc/playlist/playlist_bloc.dart';
import 'package:owlsonic/layers/presentation/shared/models/ui_error_localization.dart';
import 'package:owlsonic/layers/presentation/features/playlist/ui/playlist_archive_screen.dart';
import 'package:owlsonic/layers/presentation/features/playlist/ui/widgets/playlist_cover.dart';
import 'package:owlsonic/layers/presentation/features/playlist/ui/widgets/sheets/create_playlist_sheet.dart';

class AllPlaylistsScreen extends StatelessWidget {
  const AllPlaylistsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final desktop = AppLayout.isDesktopPlatform;
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        backgroundColor: AppColors.bg,
        automaticallyImplyLeading: !desktop,
        title: Text(context.tr('allPlaylists.title'), style: AppText.display2),
        actions: [
          IconButton(
            key: const ValueKey('playlists-archive-button'),
            tooltip: context.tr('smartCleanup.archiveTitle'),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => const PlaylistArchiveScreen(),
              ),
            ),
            icon: const Icon(Icons.inventory_2_outlined, color: AppColors.text),
          ),
          IconButton(
            onPressed: () => showCreatePlaylist(context),
            icon: const Icon(Icons.add, color: AppColors.text),
          ),
        ],
      ),
      body: BlocBuilder<PlaylistBloc, PlaylistState>(
        builder: (context, state) {
          if (state is PlaylistLoading) {
            return const Center(
              child: CircularProgressIndicator(color: AppColors.accent),
            );
          }
          if (state is PlaylistError) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Text(
                  state.error.localized(context),
                  style: GoogleFonts.figtree(
                    fontSize: 14,
                    color: AppColors.textSub,
                  ),
                  textAlign: TextAlign.center,
                ),
              ),
            );
          }
          if (state is! PlaylistLoaded) {
            return const SizedBox.shrink();
          }

          final playlists = state.playlists;

          if (playlists.isEmpty) {
            return Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.queue_music_outlined,
                    size: 64,
                    color: AppColors.muted2,
                  ),
                  const SizedBox(height: 16),
                  Text(
                    context.tr('allPlaylists.empty'),
                    style: GoogleFonts.outfit(
                      fontSize: 18,
                      fontWeight: FontWeight.w600,
                      color: AppColors.textSub,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    context.tr('allPlaylists.emptySub'),
                    style: GoogleFonts.figtree(
                      fontSize: 13,
                      color: AppColors.muted,
                    ),
                  ),
                  const SizedBox(height: 24),
                  ElevatedButton.icon(
                    onPressed: () => showCreatePlaylist(context),
                    icon: const Icon(Icons.add, size: 20),
                    label: Text(context.tr('allPlaylists.create')),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.surface2,
                      foregroundColor: AppColors.text,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                        side: const BorderSide(color: AppColors.border),
                      ),
                    ),
                  ),
                ],
              ),
            );
          }

          return LayoutBuilder(
            builder: (context, constraints) {
              final sidePadding = AppLayout.horizontalPaddingFor(
                constraints.maxWidth,
              );
              return GridView.builder(
                padding: EdgeInsets.fromLTRB(sidePadding, 8, sidePadding, 24),
                gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                  maxCrossAxisExtent: 220,
                  childAspectRatio: 0.72,
                  crossAxisSpacing: 12,
                  mainAxisSpacing: 12,
                ),
                itemCount: playlists.length,
                itemBuilder: (context, index) =>
                    _PlaylistGridCard(playlist: playlists[index]),
              );
            },
          );
        },
      ),
    );
  }
}

class _PlaylistGridCard extends StatelessWidget {
  final PlaylistSummary playlist;
  const _PlaylistGridCard({required this.playlist});

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: () {
        context.pushNamed(
          AppRouterNames.playlist,
          pathParameters: {'id': playlist.id},
        );
      },
      child: Container(
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppColors.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: PlaylistCover(
                imageUrl: playlist.imageUrl,
                generatedImageUrls: playlist.coverImageUrls,
                width: double.infinity,
                height: double.infinity,
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(14),
                ),
                placeholderIconSize: 48,
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    playlist.name,
                    style: GoogleFonts.outfit(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.2,
                      color: AppColors.text,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    context.tr(
                      'common.trackCount',
                      namedArgs: {'count': '${playlist.trackCount}'},
                    ),
                    style: GoogleFonts.figtree(
                      fontSize: 11,
                      color: AppColors.muted2,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
