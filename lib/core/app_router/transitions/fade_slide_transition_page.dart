import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:owlsonic/core/layout/app_layout.dart';
import 'package:owlsonic/core/themes/app_theme.dart';

Widget _mobileFadeSlide(
  Animation<double> animation,
  Animation<double> secondaryAnimation,
  Widget child,
) {
  final fadeOut = CurvedAnimation(
    parent: secondaryAnimation,
    curve: AppAnim.exit,
  );
  final fadeIn = CurvedAnimation(parent: animation, curve: AppAnim.enter);
  final slideIn = Tween<Offset>(
    begin: const Offset(0, 0.04),
    end: Offset.zero,
  ).animate(fadeIn);

  return FadeTransition(
    opacity: Tween<double>(begin: 0.85, end: 1).animate(fadeOut),
    child: FadeTransition(
      opacity: fadeIn,
      child: SlideTransition(position: slideIn, child: child),
    ),
  );
}

/// Unified transition for top-level sidebar destinations on desktop (`Home`,
/// `Library`, `Wave`, `History`, `Add Music`, `All Playlists`, `Account`,
/// `Settings`): a crisp, 140ms `easeOutCubic` fade over an opaque background
/// with `0ms` reverse duration so outgoing tabs never collide with incoming
/// tabs or slide sideways like mobile screens.
class DesktopTabTransitionPage<T> extends CustomTransitionPage<T> {
  DesktopTabTransitionPage({
    required super.child,
    super.key,
    bool mobileInstant = false,
  }) : super(
         transitionDuration: AppLayout.isDesktopPlatform
             ? AppAnim.desktopTab
             : (mobileInstant ? Duration.zero : AppAnim.normal),
         reverseTransitionDuration: AppLayout.isDesktopPlatform
             ? Duration.zero
             : (mobileInstant ? Duration.zero : AppAnim.fast),
         transitionsBuilder: (context, animation, secondaryAnimation, child) {
           if (AppLayout.isDesktopPlatform) {
             final curved = CurvedAnimation(
               parent: animation,
               curve: AppAnim.desktopCurve,
             );
             return ColoredBox(
               color: AppColors.bg,
               child: FadeTransition(opacity: curved, child: child),
             );
           }
           if (mobileInstant) return child;
           return _mobileFadeSlide(animation, secondaryAnimation, child);
         },
       );
}

/// Drill-down screen transition (`Playlist`, `Artist`, `Catalog`, `MoodMap`).
/// On desktop: 180ms `easeOutCubic` fade + subtle 6px vertical settle over an
/// opaque background. On mobile: snappy 280ms fade + 12px rise.
class FadeSlideTransitionPage<T> extends CustomTransitionPage<T> {
  FadeSlideTransitionPage({required super.child, super.key})
    : super(
        transitionDuration: AppLayout.isDesktopPlatform
            ? AppAnim.desktopPush
            : AppAnim.normal,
        reverseTransitionDuration: AppLayout.isDesktopPlatform
            ? AppAnim.desktopPushReverse
            : AppAnim.fast,
        transitionsBuilder: (context, animation, secondaryAnimation, child) {
          if (AppLayout.isDesktopPlatform) {
            final curved = CurvedAnimation(
              parent: animation,
              curve: AppAnim.desktopCurve,
              reverseCurve: AppAnim.desktopExitCurve,
            );
            final slide = Tween<Offset>(
              begin: const Offset(0, 0.012),
              end: Offset.zero,
            ).animate(curved);
            return ColoredBox(
              color: AppColors.bg,
              child: FadeTransition(
                opacity: curved,
                child: SlideTransition(position: slide, child: child),
              ),
            );
          }
          return _mobileFadeSlide(animation, secondaryAnimation, child);
        },
      );
}
