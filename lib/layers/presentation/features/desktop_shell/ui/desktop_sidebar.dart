import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:owlsonic/core/app_router/app_router_names.dart';
import 'package:owlsonic/core/layout/app_layout.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/core/utils/locale_keys.dart';
import 'package:owlsonic/layers/domain/entities/playlist.dart';
import 'package:owlsonic/layers/presentation/features/account/bloc/cloud_session_cubit.dart';
import 'package:owlsonic/layers/presentation/features/playlist/bloc/playlist/playlist_bloc.dart';
import 'package:owlsonic/layers/presentation/features/playlist/ui/widgets/playlist_cover.dart';
import 'package:owlsonic/layers/presentation/features/playlist/ui/widgets/sheets/create_playlist_sheet.dart';
import 'package:owlsonic/layers/presentation/features/search/ui/search_screen.dart';
import 'package:owlsonic/layers/presentation/features/track/bloc/track/track_bloc.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/owlsonic_glyph.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/owlsonic_logo.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/snackbars/custom_snack_bar.dart';
import 'package:uuid/uuid.dart';

/// Persistent navigation + library column. Expanded on standard/large windows,
/// an icon rail on compact ones.
class DesktopSidebar extends StatelessWidget {
  const DesktopSidebar({
    super.key,
    required this.compact,
    this.onSearch,
    this.createPlaylistTrigger,
  });

  final bool compact;
  final VoidCallback? onSearch;
  final ValueListenable<int>? createPlaylistTrigger;

  @override
  Widget build(BuildContext context) {
    final path = GoRouter.of(
      context,
    ).routerDelegate.currentConfiguration.uri.path;
    bool at(String name) => path == '/$name';
    final trackCount = context.select<TrackBloc, int?>(
      (bloc) => bloc.state is TrackLoaded
          ? (bloc.state as TrackLoaded).tracks.length
          : null,
    );

    return Container(
      width: compact ? AppLayout.compactRailWidth : AppLayout.sidebarWidth,
      decoration: const BoxDecoration(
        color: AppColors.surface,
        border: Border(right: BorderSide(color: AppColors.border)),
      ),
      child: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(compact ? 0 : 22, 24, 8, 20),
              child: Align(
                alignment: compact ? Alignment.center : Alignment.centerLeft,
                child: OwlSonicLogo(width: compact ? 44 : 104),
              ),
            ),
            SidebarNavItem(
              label: context.tr('nav.home'),
              icon: Icons.home_outlined,
              selected: at(AppRouterNames.home),
              compact: compact,
              onTap: () => context.goNamed(AppRouterNames.home),
            ),
            SidebarNavItem(
              key: const ValueKey('sidebar-search'),
              label: context.tr('nav.search'),
              icon: Icons.search_rounded,
              selected:
                  at(AppRouterNames.search) ||
                  path.startsWith('/${AppRouterNames.catalog}'),
              compact: compact,
              onTap:
                  onSearch ??
                  () {
                    context.goNamed(AppRouterNames.search);
                    SearchScreen.requestFocus();
                  },
            ),
            SidebarNavItem(
              label: context.tr('library.title'),
              glyph: OwlSonicGlyphType.library,
              selected:
                  at(AppRouterNames.library) ||
                  path.startsWith('/${AppRouterNames.artist}/'),
              compact: compact,
              trailing: trackCount == null ? null : '$trackCount',
              onTap: () => context.goNamed(AppRouterNames.library),
            ),
            SidebarNavItem(
              key: const ValueKey('sidebar-wave'),
              label: context.tr('waveSession.title'),
              glyph: OwlSonicGlyphType.wave,
              // Mood Map is part of Wave, so Wave stays selected inside it.
              selected: at(AppRouterNames.wave) || at(AppRouterNames.moodMap),
              compact: compact,
              onTap: () => context.goNamed(AppRouterNames.wave),
            ),
            SidebarNavItem(
              label: context.tr('home.historySidebar'),
              glyph: OwlSonicGlyphType.history,
              selected: at(AppRouterNames.history),
              compact: compact,
              onTap: () => context.goNamed(AppRouterNames.history),
            ),
            SidebarNavItem(
              key: const ValueKey('sidebar-add-music'),
              label: context.tr('home.addMusic'),
              icon: Icons.add_circle_outline_rounded,
              selected: at(AppRouterNames.importMusic),
              compact: compact,
              onTap: () => context.goNamed(AppRouterNames.importMusic),
            ),
            const SizedBox(height: 8),
            const Divider(height: 1, color: AppColors.border),
            Expanded(
              child: compact
                  ? ListView(
                      padding: const EdgeInsets.only(top: 8),
                      children: [
                        SidebarNavItem(
                          label: context.tr('nav.allPlaylists'),
                          icon: Icons.queue_music_outlined,
                          selected: at(AppRouterNames.allPlaylists),
                          compact: true,
                          onTap: () =>
                              context.goNamed(AppRouterNames.allPlaylists),
                        ),
                        SidebarNavItem(
                          label: context.tr('nav.newPlaylist'),
                          icon: Icons.add_rounded,
                          selected: false,
                          compact: true,
                          onTap: () => showCreatePlaylist(context),
                        ),
                      ],
                    )
                  : _LibrarySection(
                      path: path,
                      createPlaylistTrigger: createPlaylistTrigger,
                    ),
            ),
            const Divider(height: 1, color: AppColors.border),
            const SizedBox(height: 8),
            BlocBuilder<CloudSessionCubit, CloudSessionState>(
              buildWhen: (a, b) => a != b,
              builder: (context, session) => SidebarNavItem(
                key: const ValueKey('sidebar-account'),
                label: context.tr('nav.account'),
                icon: session.signedIn
                    ? Icons.person_rounded
                    : Icons.person_outline_rounded,
                selected: at(AppRouterNames.account),
                compact: compact,
                indicator: session.signedIn,
                onTap: () => context.goNamed(AppRouterNames.account),
              ),
            ),
            SidebarNavItem(
              label: context.tr('settings.title'),
              icon: Icons.settings_outlined,
              selected: at(AppRouterNames.settings),
              compact: compact,
              onTap: () => context.goNamed(AppRouterNames.settings),
            ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }
}

class _LibrarySection extends StatefulWidget {
  const _LibrarySection({required this.path, this.createPlaylistTrigger});

  final String path;
  final ValueListenable<int>? createPlaylistTrigger;

  @override
  State<_LibrarySection> createState() => _LibrarySectionState();
}

class _LibrarySectionState extends State<_LibrarySection> {
  final _nameController = TextEditingController();
  final _focusNode = FocusNode();
  bool _creating = false;
  bool _submitting = false;
  String? _operationId;

  @override
  void initState() {
    super.initState();
    widget.createPlaylistTrigger?.addListener(_openComposer);
  }

  @override
  void didUpdateWidget(covariant _LibrarySection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.createPlaylistTrigger != widget.createPlaylistTrigger) {
      oldWidget.createPlaylistTrigger?.removeListener(_openComposer);
      widget.createPlaylistTrigger?.addListener(_openComposer);
    }
  }

  @override
  void dispose() {
    widget.createPlaylistTrigger?.removeListener(_openComposer);
    _nameController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _openComposer() {
    if (!mounted) return;
    setState(() => _creating = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _focusNode.requestFocus();
      if (_nameController.text.isNotEmpty) {
        _nameController.selection = TextSelection(
          baseOffset: 0,
          extentOffset: _nameController.text.length,
        );
      }
    });
  }

  void _cancelComposer() {
    if (_submitting) return;
    _focusNode.unfocus();
    setState(() {
      _creating = false;
      _operationId = null;
      _nameController.clear();
    });
  }

  void _submitComposer() {
    final name = _nameController.text.trim();
    if (name.isEmpty || _submitting) return;
    final operationId = const Uuid().v7();
    setState(() {
      _submitting = true;
      _operationId = operationId;
    });
    context.read<PlaylistBloc>().add(
      CreatePlaylistEvent(
        Playlist(
          id: operationId,
          name: name,
          trackIds: const [],
          imageUrl: null,
          createdAt: DateTime.now(),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final playlists = context.select<PlaylistBloc, List<PlaylistSummary>>(
      (bloc) => bloc.state is PlaylistLoaded
          ? (bloc.state as PlaylistLoaded).playlists
          : const [],
    );
    final recent = [...playlists]
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));

    return BlocListener<PlaylistBloc, PlaylistState>(
      listener: (context, state) {
        final opId = _operationId;
        if (state is! PlaylistLoaded || opId == null) return;
        if (state.completedOperationId == opId) {
          setState(() {
            _creating = false;
            _submitting = false;
            _operationId = null;
            _nameController.clear();
          });
          context.goNamed(
            AppRouterNames.playlist,
            pathParameters: {'id': opId},
          );
        } else if (state.failedOperationId == opId) {
          setState(() {
            _submitting = false;
            _operationId = null;
          });
          if (state.error != null) {
            CustomSnackBar.uiError(context, state.error!);
          }
        }
      },
      child: ListView(
        padding: const EdgeInsets.only(top: 14),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(26, 0, 16, 6),
            child: Text(
              context.tr('nav.yourLibrary').toUpperCase(),
              style: AppText.label,
            ),
          ),
          SidebarNavItem(
            label: context.tr('nav.allPlaylists'),
            icon: Icons.queue_music_outlined,
            selected: widget.path == '/${AppRouterNames.allPlaylists}',
            compact: false,
            onTap: () => context.goNamed(AppRouterNames.allPlaylists),
          ),
          SidebarNavItem(
            key: const ValueKey('sidebar-new-playlist'),
            label: context.tr('nav.newPlaylist'),
            icon: Icons.add_rounded,
            selected: _creating,
            compact: false,
            onTap: () => _creating ? _cancelComposer() : _openComposer(),
          ),
          AnimatedSize(
            duration: AppAnim.desktopTab,
            curve: AppAnim.desktopCurve,
            alignment: Alignment.topCenter,
            child: _creating
                ? _InlinePlaylistComposer(
                    controller: _nameController,
                    focusNode: _focusNode,
                    submitting: _submitting,
                    onSubmit: _submitComposer,
                    onCancel: _cancelComposer,
                  )
                : const SizedBox.shrink(),
          ),
          const SizedBox(height: 6),
          for (final playlist in recent.take(12))
            _SidebarPlaylistItem(
              playlist: playlist,
              selected:
                  widget.path == '/${AppRouterNames.playlist}/${playlist.id}',
            ),
        ],
      ),
    );
  }
}

class _InlinePlaylistComposer extends StatelessWidget {
  const _InlinePlaylistComposer({
    required this.controller,
    required this.focusNode,
    required this.submitting,
    required this.onSubmit,
    required this.onCancel,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final bool submitting;
  final VoidCallback onSubmit;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 2),
      child: Focus(
        onKeyEvent: (node, event) {
          if (event is KeyDownEvent &&
              event.logicalKey == LogicalKeyboardKey.escape) {
            onCancel();
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: Container(
          padding: const EdgeInsets.fromLTRB(8, 6, 6, 6),
          decoration: BoxDecoration(
            color: AppColors.surface2,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: AppColors.borderAct),
          ),
          child: Row(
            children: [
              Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  color: AppColors.surface3,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: const Icon(
                  Icons.queue_music_rounded,
                  size: 15,
                  color: AppColors.textSub,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: TextField(
                  key: const ValueKey('sidebar-inline-playlist-input'),
                  controller: controller,
                  focusNode: focusNode,
                  enabled: !submitting,
                  autofocus: true,
                  maxLength: 50,
                  maxLines: 1,
                  style: AppText.bodyS.copyWith(
                    color: AppColors.text,
                    fontWeight: FontWeight.w600,
                  ),
                  textInputAction: TextInputAction.done,
                  onSubmitted: (_) => onSubmit(),
                  decoration: InputDecoration(
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(vertical: 4),
                    hintText: LocaleKeys.playlistCreateName.tr(),
                    hintStyle: AppText.bodyS.copyWith(color: AppColors.muted),
                    counterText: '',
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                  ),
                ),
              ),
              ValueListenableBuilder<TextEditingValue>(
                valueListenable: controller,
                builder: (context, value, _) {
                  final canSubmit = value.text.trim().isNotEmpty && !submitting;
                  return Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (submitting)
                        const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 6),
                          child: SizedBox.square(
                            dimension: 14,
                            child: CircularProgressIndicator(strokeWidth: 1.5),
                          ),
                        )
                      else if (canSubmit)
                        InkWell(
                          key: const ValueKey('sidebar-inline-playlist-submit'),
                          borderRadius: BorderRadius.circular(6),
                          onTap: onSubmit,
                          child: const Padding(
                            padding: EdgeInsets.all(4),
                            child: Icon(
                              Icons.check_rounded,
                              size: 16,
                              color: AppColors.accent,
                            ),
                          ),
                        ),
                      InkWell(
                        key: const ValueKey('sidebar-inline-playlist-cancel'),
                        borderRadius: BorderRadius.circular(6),
                        onTap: onCancel,
                        child: const Padding(
                          padding: EdgeInsets.all(4),
                          child: Icon(
                            Icons.close_rounded,
                            size: 15,
                            color: AppColors.muted,
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SidebarPlaylistItem extends StatelessWidget {
  const _SidebarPlaylistItem({required this.playlist, required this.selected});

  final PlaylistSummary playlist;
  final bool selected;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 1),
    child: AnimatedContainer(
      duration: AppAnim.desktopTab,
      curve: AppAnim.desktopCurve,
      decoration: BoxDecoration(
        color: selected ? AppColors.surface2 : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          hoverColor: AppColors.surface2.withValues(alpha: 0.65),
          onTap: () => context.goNamed(
            AppRouterNames.playlist,
            pathParameters: {'id': playlist.id},
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
            child: Row(
              children: [
                PlaylistCover(
                  imageUrl: playlist.imageUrl,
                  generatedImageUrls: playlist.coverImageUrls,
                  size: 32,
                  borderRadius: BorderRadius.circular(6),
                  placeholderIconSize: 14,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      AnimatedDefaultTextStyle(
                        duration: AppAnim.desktopTab,
                        curve: AppAnim.desktopCurve,
                        style: AppText.bodyS.copyWith(
                          color: selected
                              ? AppColors.text
                              : AppColors.imageOverlay,
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w400,
                        ),
                        child: Text(
                          playlist.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      Text(
                        context.tr(
                          'nav.tracksCount',
                          namedArgs: {'count': '${playlist.trackCount}'},
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppText.bodyXS,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

class SidebarNavItem extends StatelessWidget {
  const SidebarNavItem({
    super.key,
    required this.label,
    required this.selected,
    required this.compact,
    required this.onTap,
    this.glyph,
    this.icon,
    this.trailing,
    this.indicator = false,
  });

  final String label;
  final bool selected;
  final bool compact;
  final VoidCallback onTap;
  final OwlSonicGlyphType? glyph;
  final IconData? icon;
  final String? trailing;

  /// Small dot on the icon, e.g. signed-in state.
  final bool indicator;

  @override
  Widget build(BuildContext context) {
    final color = selected ? AppColors.text : AppColors.textSub;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 1),
      child: Tooltip(
        message: label,
        child: AnimatedContainer(
          duration: AppAnim.desktopTab,
          curve: AppAnim.desktopCurve,
          decoration: BoxDecoration(
            color: selected ? AppColors.surface2 : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(10),
              hoverColor: AppColors.surface2.withValues(alpha: 0.65),
              onTap: onTap,
              child: Stack(
                alignment: Alignment.centerLeft,
                children: [
                  AnimatedContainer(
                    duration: AppAnim.desktopTab,
                    curve: AppAnim.desktopCurve,
                    width: 3,
                    height: selected ? 16 : 0,
                    decoration: BoxDecoration(
                      color: selected ? AppColors.accent : Colors.transparent,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                  Padding(
                    padding: EdgeInsets.symmetric(
                      horizontal: compact ? 0 : 12,
                      vertical: 10,
                    ),
                    child: Row(
                      mainAxisAlignment: compact
                          ? MainAxisAlignment.center
                          : MainAxisAlignment.start,
                      children: [
                        if (glyph != null)
                          OwlSonicGlyph(type: glyph!, size: 20, color: color)
                        else if (indicator)
                          Stack(
                            clipBehavior: Clip.none,
                            children: [
                              Icon(icon, size: 20, color: color),
                              const Positioned(
                                right: -2,
                                top: -2,
                                child: _IndicatorDot(),
                              ),
                            ],
                          )
                        else
                          Icon(icon, size: 20, color: color),
                        if (!compact) ...[
                          const SizedBox(width: 12),
                          Expanded(
                            child: AnimatedDefaultTextStyle(
                              duration: AppAnim.desktopTab,
                              curve: AppAnim.desktopCurve,
                              style: AppText.bodyM.copyWith(
                                color: color,
                                fontWeight: selected
                                    ? FontWeight.w600
                                    : FontWeight.w400,
                              ),
                              child: Text(
                                label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ),
                          if (trailing != null)
                            Text(trailing!, style: AppText.bodyXS),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _IndicatorDot extends StatelessWidget {
  const _IndicatorDot();

  @override
  Widget build(BuildContext context) => Container(
    key: const ValueKey('account-signed-in-dot'),
    width: 7,
    height: 7,
    decoration: BoxDecoration(
      color: AppColors.accent,
      shape: BoxShape.circle,
      border: Border.all(color: AppColors.surface, width: 1.5),
    ),
  );
}
