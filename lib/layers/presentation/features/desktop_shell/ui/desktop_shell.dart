import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:owlsonic/core/app_router/app_router_names.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/layout/app_layout.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/presentation/features/desktop_shell/ui/desktop_context_panel.dart';
import 'package:owlsonic/layers/presentation/features/desktop_shell/ui/desktop_drop_target.dart';
import 'package:owlsonic/layers/presentation/features/desktop_shell/ui/desktop_player_bar.dart';
import 'package:owlsonic/layers/presentation/features/desktop_shell/ui/desktop_sidebar.dart';
import 'package:owlsonic/layers/presentation/features/import_music/bloc/import_workspace/import_workspace_cubit.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/features/search/ui/search_screen.dart';
import 'package:owlsonic/layers/presentation/features/track/bloc/track/track_bloc.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/snackbars/custom_snack_bar.dart';

/// macOS / Windows / Linux shell:
/// `[ sidebar ][ content ][ optional context panel ]` over a player bar; the
/// sidebar (Cmd/Ctrl+B) and the context panel can both be hidden.
/// Chosen by platform, never by window width.
class DesktopShell extends StatelessWidget {
  const DesktopShell({super.key, required this.child});

  final Widget child;

  /// Opens the inline playlist composer inside the expanded desktop sidebar
  /// (unhiding the sidebar if needed). Returns `false` on compact icon-rail
  /// windows or when no [DesktopShell] ancestor is present.
  static bool requestInlineCreatePlaylist(BuildContext context) {
    final shell = context.findAncestorStateOfType<_DesktopShellBodyState>();
    if (shell == null || !shell.mounted) return false;
    final width = MediaQuery.sizeOf(shell.context).width;
    if (AppLayout.isCompactDesktop(width)) return false;
    shell._startInlinePlaylistCreation();
    return true;
  }

  @override
  Widget build(BuildContext context) => BlocProvider<ImportWorkspaceCubit>(
    // Lives with the shell so a scan/import keeps running while the user
    // navigates, and drops anywhere in the window can feed it.
    create: (_) => getIt<ImportWorkspaceCubit>(),
    child: _DesktopShellBody(child: child),
  );
}

class _DesktopShellBody extends StatefulWidget {
  const _DesktopShellBody({required this.child});

  final Widget child;

  @override
  State<_DesktopShellBody> createState() => _DesktopShellBodyState();
}

class _DesktopShellBodyState extends State<_DesktopShellBody> {
  /// `null` = automatic (open on very wide windows while something plays).
  bool? _contextChoice;

  /// Right slide-over drawer for narrower desktop windows (< 1200px).
  bool _narrowContextOpen = false;

  /// Whether the right context panel is currently showing Lyrics instead of Queue.
  bool _contextShowLyrics = false;

  /// The left navigation column can be collapsed to give content the room.
  bool _sidebarHidden = false;

  final ValueNotifier<int> _createPlaylistTrigger = ValueNotifier<int>(0);

  @override
  void dispose() {
    _createPlaylistTrigger.dispose();
    super.dispose();
  }

  void _startInlinePlaylistCreation() {
    if (_sidebarHidden) {
      setState(() => _sidebarHidden = false);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _createPlaylistTrigger.value++;
      });
      return;
    }
    _createPlaylistTrigger.value++;
  }

  bool get _isTyping {
    final focus = FocusManager.instance.primaryFocus?.context;
    return focus?.widget is EditableText ||
        focus?.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  bool _docked(double width, bool hasTrack) =>
      width >= AppLayout.contextPanelDockWidth &&
      (_contextChoice ??
          (width >= AppLayout.contextPanelAutoWidth && hasTrack));

  void _navigate(String name) {
    if (_isTyping) FocusManager.instance.primaryFocus?.unfocus();
    context.goNamed(name);
  }

  void _openSearch() {
    context.goNamed(AppRouterNames.search);
    SearchScreen.requestFocus();
  }

  void _toggleContext(double width, bool docked) {
    if (width >= AppLayout.contextPanelDockWidth) {
      setState(() {
        _narrowContextOpen = false;
        if (docked && _contextShowLyrics) {
          _contextShowLyrics = false;
        } else {
          _contextShowLyrics = false;
          _contextChoice = !docked;
        }
      });
      return;
    }
    setState(() {
      if (_narrowContextOpen && _contextShowLyrics) {
        _contextShowLyrics = false;
      } else {
        _contextShowLyrics = false;
        _narrowContextOpen = !_narrowContextOpen;
      }
    });
  }

  void _toggleLyrics(double width, bool docked) {
    if (width >= AppLayout.contextPanelDockWidth) {
      setState(() {
        _narrowContextOpen = false;
        if (docked && _contextShowLyrics) {
          _contextChoice = false;
          _contextShowLyrics = false;
        } else {
          _contextChoice = true;
          _contextShowLyrics = true;
        }
      });
      return;
    }
    setState(() {
      if (_narrowContextOpen && _contextShowLyrics) {
        _narrowContextOpen = false;
        _contextShowLyrics = false;
      } else {
        _narrowContextOpen = true;
        _contextShowLyrics = true;
      }
    });
  }

  void _toggleSidebar() => setState(() => _sidebarHidden = !_sidebarHidden);

  void _handleDrop(List<String> paths) {
    context.read<ImportWorkspaceCubit>().addPaths(paths);
    context.goNamed(AppRouterNames.importMusic);
  }

  /// Runs even if the user navigated away from Import while it was working.
  void _onImportFinished(BuildContext context, ImportWorkspaceState state) {
    final added = state.lastAddedCount;
    if (added == 0) return;
    // The library also refreshes from the DB change stream; this makes it
    // explicit so Home/Library/sidebar never lag behind a finished import.
    context.read<TrackBloc>().add(LoadTracksEvent());
    CustomSnackBar.success(
      context,
      added == 1
          ? context.tr('import.toastAddedOne')
          : context.tr('import.toastAdded', namedArgs: {'count': '$added'}),
    );
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final command =
        HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed;
    if (command && key == LogicalKeyboardKey.keyK) {
      _openSearch();
      return KeyEventResult.handled;
    }
    if (!_isTyping && command && key == LogicalKeyboardKey.keyB) {
      _toggleSidebar();
      return KeyEventResult.handled;
    }
    if (!_isTyping && command && key == LogicalKeyboardKey.keyO) {
      _navigate(AppRouterNames.importMusic);
      return KeyEventResult.handled;
    }
    if (!_isTyping && key == LogicalKeyboardKey.space) {
      context.read<PlayerBloc>().add(PlayerPlayPauseToggled());
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaPlayPause) {
      context.read<PlayerBloc>().add(PlayerPlayPauseToggled());
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaTrackNext) {
      context.read<PlayerBloc>().add(PlayerSkippedNext());
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaTrackPrevious) {
      context.read<PlayerBloc>().add(PlayerSkippedPrevious());
      return KeyEventResult.handled;
    }
    if (!_isTyping && key == LogicalKeyboardKey.escape) {
      if (Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
        return KeyEventResult.handled;
      }
      if (_narrowContextOpen) {
        setState(() => _narrowContextOpen = false);
        return KeyEventResult.handled;
      }
      final width = MediaQuery.sizeOf(context).width;
      final hasTrack = context.read<PlayerBloc>().state.currentTrack != null;
      if (_docked(width, hasTrack)) {
        setState(() => _contextChoice = false);
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final compact = AppLayout.isCompactDesktop(width);
    final hasTrack = context.select<PlayerBloc, bool>(
      (bloc) => bloc.state.currentTrack != null,
    );
    final docked = _docked(width, hasTrack);
    final slideOverOpen =
        width < AppLayout.contextPanelDockWidth && _narrowContextOpen;
    final anyContextOpen = docked || slideOverOpen;

    return BlocListener<ImportWorkspaceCubit, ImportWorkspaceState>(
      listenWhen: (previous, current) =>
          previous.completionSerial != current.completionSerial,
      listener: _onImportFinished,
      child: Focus(
        autofocus: true,
        onKeyEvent: _handleKey,
        child: Scaffold(
          backgroundColor: AppColors.bg,
          body: DesktopDropTarget(
            onPaths: _handleDrop,
            child: Column(
              children: [
                Expanded(
                  child: Row(
                    children: [
                      AnimatedSwitcher(
                        duration: AppAnim.desktopPanel,
                        switchInCurve: AppAnim.desktopCurve,
                        switchOutCurve: AppAnim.desktopExitCurve,
                        transitionBuilder: (child, animation) => ClipRect(
                          child: SizeTransition(
                            axis: Axis.horizontal,
                            alignment: Alignment.centerRight,
                            sizeFactor: animation,
                            child: FadeTransition(
                              opacity: animation,
                              child: child,
                            ),
                          ),
                        ),
                        child: _sidebarHidden
                            ? const SizedBox.shrink(
                                key: ValueKey('sidebar-hidden'),
                              )
                            : DesktopSidebar(
                                key: const ValueKey('sidebar-visible'),
                                compact: compact,
                                onSearch: _openSearch,
                                createPlaylistTrigger: _createPlaylistTrigger,
                              ),
                      ),
                      Expanded(
                        child: Stack(
                          children: [
                            Positioned.fill(child: widget.child),
                            if (slideOverOpen)
                              Positioned.fill(
                                child: GestureDetector(
                                  behavior: HitTestBehavior.translucent,
                                  onTap: () => setState(
                                    () => _narrowContextOpen = false,
                                  ),
                                  child: const SizedBox.expand(),
                                ),
                              ),
                            Positioned(
                              top: 0,
                              bottom: 0,
                              right: 0,
                              child: AnimatedSwitcher(
                                duration: AppAnim.desktopPanel,
                                switchInCurve: AppAnim.desktopCurve,
                                switchOutCurve: AppAnim.desktopExitCurve,
                                transitionBuilder: (child, animation) =>
                                    ClipRect(
                                      child: SlideTransition(
                                        position: Tween<Offset>(
                                          begin: const Offset(1, 0),
                                          end: Offset.zero,
                                        ).animate(animation),
                                        child: FadeTransition(
                                          opacity: animation,
                                          child: child,
                                        ),
                                      ),
                                    ),
                                child: slideOverOpen
                                    ? DecoratedBox(
                                        key: const ValueKey(
                                          'context-slide-over',
                                        ),
                                        decoration: const BoxDecoration(
                                          boxShadow: AppShadows.cover,
                                        ),
                                        child: DesktopContextPanel(
                                          showLyrics: _contextShowLyrics,
                                          onShowLyricsChanged: (v) => setState(
                                            () => _contextShowLyrics = v,
                                          ),
                                          onClose: () => setState(
                                            () => _narrowContextOpen = false,
                                          ),
                                        ),
                                      )
                                    : const SizedBox.shrink(
                                        key: ValueKey('context-slide-closed'),
                                      ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      AnimatedSwitcher(
                        duration: AppAnim.desktopPanel,
                        switchInCurve: AppAnim.desktopCurve,
                        switchOutCurve: AppAnim.desktopExitCurve,
                        transitionBuilder: (child, animation) => ClipRect(
                          child: SizeTransition(
                            axis: Axis.horizontal,
                            alignment: Alignment.centerLeft,
                            sizeFactor: animation,
                            child: FadeTransition(
                              opacity: animation,
                              child: child,
                            ),
                          ),
                        ),
                        child: docked
                            ? DesktopContextPanel(
                                key: const ValueKey('context-visible'),
                                showLyrics: _contextShowLyrics,
                                onShowLyricsChanged: (v) =>
                                    setState(() => _contextShowLyrics = v),
                                onClose: () =>
                                    setState(() => _contextChoice = false),
                              )
                            : const SizedBox.shrink(
                                key: ValueKey('context-hidden'),
                              ),
                      ),
                    ],
                  ),
                ),
                DesktopPlayerBar(
                  onOpenPlayer: () => _toggleContext(width, docked),
                  onToggleContext: () => _toggleContext(width, docked),
                  contextOpen: anyContextOpen,
                  onToggleLyrics: () => _toggleLyrics(width, docked),
                  lyricsOpen: anyContextOpen && _contextShowLyrics,
                  onToggleSidebar: _toggleSidebar,
                  sidebarOpen: !_sidebarHidden,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
