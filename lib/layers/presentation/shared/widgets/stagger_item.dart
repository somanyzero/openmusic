import 'package:flutter/material.dart';
import 'package:owlsonic/core/layout/app_layout.dart';
import 'package:owlsonic/core/themes/app_theme.dart';

/// Wraps a list item with a staggered fade + rise entrance animation on mobile.
/// On desktop platforms items appear monolithically with the tab transition.
class StaggerItem extends StatefulWidget {
  const StaggerItem({
    super.key,
    required this.index,
    required this.child,
    this.maxStaggered = 12,
  });

  final int index;
  final Widget child;

  /// Items beyond this index appear instantly (avoids delay during fast scroll).
  final int maxStaggered;

  @override
  State<StaggerItem> createState() => _StaggerItemState();
}

class _StaggerItemState extends State<StaggerItem>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;
  Animation<double>? _opacity;
  Animation<Offset>? _slide;

  @override
  void initState() {
    super.initState();
    if (AppLayout.isDesktopPlatform) return;
    final controller = AnimationController(
      vsync: this,
      duration: AppAnim.normal,
    );
    _controller = controller;
    _opacity = CurvedAnimation(parent: controller, curve: AppAnim.enter);
    _slide = Tween<Offset>(
      begin: const Offset(0, 0.06),
      end: Offset.zero,
    ).animate(CurvedAnimation(parent: controller, curve: AppAnim.enter));

    final delay = widget.index < widget.maxStaggered
        ? Duration(milliseconds: widget.index * 35)
        : Duration.zero;

    if (delay == Duration.zero) {
      controller.forward();
    } else {
      Future.delayed(delay, () {
        if (mounted) controller.forward();
      });
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final opacity = _opacity;
    final slide = _slide;
    if (opacity == null || slide == null) return widget.child;
    return FadeTransition(
      opacity: opacity,
      child: SlideTransition(position: slide, child: widget.child),
    );
  }
}
