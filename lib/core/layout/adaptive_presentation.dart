import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:owlsonic/core/app_router/app_router_names.dart';
import 'package:owlsonic/core/layout/app_layout.dart';
import 'package:owlsonic/core/themes/app_theme.dart';

/// Keeps presentation family tied to the operating system, even in a narrow window.
abstract final class AdaptivePresentation {
  /// Closes the surface [context] lives in, handing [result] to the caller of
  /// [showSurface]. `GoRouter.pop` is not usable for this: a desktop dialog or
  /// a bottom sheet sits on the root navigator, while go_router pops the shell
  /// navigator and throws "There is nothing to pop". When the screen was
  /// opened with `go` (no history), it falls back to Home.
  static void close<T>(BuildContext context, [T? result]) {
    final navigator = Navigator.of(context);
    if (navigator.canPop()) {
      navigator.pop(result);
      return;
    }
    context.goNamed(AppRouterNames.home);
  }

  static Future<T?> showSurface<T>(
    BuildContext context, {
    required WidgetBuilder builder,
    double maxWidth = 520,
    double maxHeight = 700,
    bool scrollControlledMobile = true,
  }) {
    if (!AppLayout.isDesktopPlatform) {
      return showModalBottomSheet<T>(
        context: context,
        useRootNavigator: true,
        backgroundColor: AppColors.sheetSurface,
        showDragHandle: false,
        clipBehavior: Clip.antiAlias,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(
            top: Radius.circular(AppRadius.xl),
          ),
        ),
        isScrollControlled: scrollControlledMobile,
        builder: builder,
      );
    }
    final size = MediaQuery.sizeOf(context);
    return showGeneralDialog<T>(
      context: context,
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      barrierColor: AppColors.sheetBarrier,
      transitionDuration: AppAnim.desktopModal,
      pageBuilder: (dialogContext, _, _) => Center(
        child: Dialog(
          backgroundColor: AppColors.sheetSurface,
          surfaceTintColor: Colors.transparent,
          elevation: 0,
          clipBehavior: Clip.antiAlias,
          insetPadding: const EdgeInsets.all(24),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.l),
            side: const BorderSide(color: AppColors.border),
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: maxWidth.clamp(
                0,
                (size.width - 48).clamp(0, double.infinity),
              ),
              maxHeight: maxHeight.clamp(
                0,
                (size.height - 48).clamp(0, double.infinity),
              ),
            ),
            child: builder(dialogContext),
          ),
        ),
      ),
      transitionBuilder: (_, animation, _, child) {
        final curved = CurvedAnimation(
          parent: animation,
          curve: AppAnim.desktopCurve,
          reverseCurve: AppAnim.desktopExitCurve,
        );
        return FadeTransition(
          opacity: curved,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.96, end: 1.0).animate(curved),
            child: child,
          ),
        );
      },
    );
  }

  /// Shows a non-blocking, anchored desktop popover right next to [anchorContext]
  /// with zero full-window backdrop darkening (`barrierColor: Colors.transparent`).
  /// Falls back to a standard bottom sheet on mobile platforms.
  static Future<T?> showPopover<T>(
    BuildContext anchorContext, {
    required WidgetBuilder builder,
    double width = 340,
    double maxHeight = 460,
  }) {
    if (!AppLayout.isDesktopPlatform) {
      return showSurface<T>(
        anchorContext,
        maxWidth: width,
        maxHeight: maxHeight,
        builder: builder,
      );
    }

    final screen = MediaQuery.sizeOf(anchorContext);
    final box = anchorContext.findRenderObject() as RenderBox?;
    Rect anchorRect;
    if (box != null && box.hasSize) {
      anchorRect = box.localToGlobal(Offset.zero) & box.size;
    } else {
      anchorRect = Rect.fromCenter(
        center: Offset(screen.width / 2, screen.height / 2),
        width: 0,
        height: 0,
      );
    }

    final effectiveWidth = width.clamp(
      220.0,
      (screen.width - 32).clamp(220.0, 600.0),
    );
    final effectiveMaxHeight = maxHeight.clamp(
      160.0,
      (screen.height - 32).clamp(160.0, 720.0),
    );

    final openLeft =
        anchorRect.left + effectiveWidth > screen.width - 16 &&
        anchorRect.right - effectiveWidth >= 16;
    final left =
        (openLeft ? anchorRect.right - effectiveWidth : anchorRect.left).clamp(
          16.0,
          (screen.width - effectiveWidth - 16).clamp(16.0, double.infinity),
        );

    final spaceBelow = screen.height - anchorRect.bottom - 16;
    final spaceAbove = anchorRect.top - 16;
    final openUp = spaceBelow < 240 && spaceAbove > spaceBelow;
    final scaleOrigin = Alignment(openLeft ? 1.0 : -1.0, openUp ? 1.0 : -1.0);

    return showGeneralDialog<T>(
      context: anchorContext,
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(
        anchorContext,
      ).modalBarrierDismissLabel,
      barrierColor: Colors.transparent,
      transitionDuration: AppAnim.desktopTab,
      pageBuilder: (dialogContext, _, _) => Stack(
        children: [
          Positioned(
            left: left,
            top: openUp
                ? null
                : (anchorRect.bottom + 6).clamp(16.0, screen.height - 160),
            bottom: openUp
                ? (screen.height - anchorRect.top + 6).clamp(
                    16.0,
                    screen.height - 160,
                  )
                : null,
            width: effectiveWidth,
            child: Material(
              color: Colors.transparent,
              child: Container(
                constraints: BoxConstraints(
                  maxHeight: openUp
                      ? spaceAbove.clamp(160.0, effectiveMaxHeight)
                      : spaceBelow.clamp(160.0, effectiveMaxHeight),
                ),
                decoration: BoxDecoration(
                  color: AppColors.sheetSurface,
                  borderRadius: BorderRadius.circular(AppRadius.m),
                  border: Border.all(color: AppColors.borderAct),
                  boxShadow: AppShadows.cover,
                ),
                clipBehavior: Clip.antiAlias,
                child: builder(dialogContext),
              ),
            ),
          ),
        ],
      ),
      transitionBuilder: (_, animation, _, child) {
        final curved = CurvedAnimation(
          parent: animation,
          curve: AppAnim.desktopCurve,
          reverseCurve: AppAnim.desktopExitCurve,
        );
        return FadeTransition(
          opacity: curved,
          child: ScaleTransition(
            alignment: scaleOrigin,
            scale: Tween<double>(begin: 0.96, end: 1.0).animate(curved),
            child: child,
          ),
        );
      },
    );
  }
}
