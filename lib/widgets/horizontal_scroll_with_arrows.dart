import 'package:flutter/material.dart';
import 'package:plezy/widgets/app_icon.dart';
import 'package:material_symbols_icons/symbols.dart';
import '../theme/mono_tokens.dart';
import '../utils/platform_detector.dart';

/// A wrapper widget that adds hover-activated navigation arrows to horizontal scrolling content.
/// The arrows only appear on desktop/web platforms and hide at scroll boundaries.
///
/// This widget creates and manages its own ScrollController internally. Use the [builder]
/// constructor to access the ScrollController for the scrollable child widget.
class HorizontalScrollWithArrows extends StatefulWidget {
  final Widget Function(ScrollController) builder;
  final double scrollAmount;
  final ScrollController? controller;

  /// Custom fork: show the arrows on every platform without hovering, as a
  /// hint that there is more content past the edge.
  final bool alwaysShowArrows;

  const HorizontalScrollWithArrows({
    super.key,
    required this.builder,
    this.scrollAmount = 0.8, // Scroll by 80% of viewport width by default
    this.controller,
    this.alwaysShowArrows = false,
  });

  @override
  State<HorizontalScrollWithArrows> createState() => _HorizontalScrollWithArrowsState();
}

class _HorizontalScrollWithArrowsState extends State<HorizontalScrollWithArrows> {
  late ScrollController _scrollController;
  late bool _ownsController;
  late final bool _listensForScrollState;
  bool _isHovering = false;
  bool _canScrollLeft = false;
  bool _canScrollRight = false;

  @override
  void initState() {
    super.initState();
    _ownsController = widget.controller == null;
    _scrollController = widget.controller ?? ScrollController();
    _listensForScrollState = widget.alwaysShowArrows || PlatformDetector.isDesktopOS();
    if (_listensForScrollState) {
      _scrollController.addListener(_updateScrollState);
      WidgetsBinding.instance.addPostFrameCallback((_) => _updateScrollState());
    }
  }

  @override
  void didUpdateWidget(covariant HorizontalScrollWithArrows oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller == widget.controller) return;

    if (_listensForScrollState) {
      _scrollController.removeListener(_updateScrollState);
    }
    if (_ownsController) {
      _scrollController.dispose();
    }
    _ownsController = widget.controller == null;
    _scrollController = widget.controller ?? ScrollController();
    if (_listensForScrollState) {
      _scrollController.addListener(_updateScrollState);
      WidgetsBinding.instance.addPostFrameCallback((_) => _updateScrollState());
    }
  }

  @override
  void dispose() {
    if (_listensForScrollState) {
      _scrollController.removeListener(_updateScrollState);
    }
    if (_ownsController) {
      _scrollController.dispose();
    }
    super.dispose();
  }

  void _updateScrollState() {
    if (!mounted || _scrollController.positions.length != 1) {
      if (mounted && (_canScrollLeft || _canScrollRight)) {
        setState(() {
          _canScrollLeft = false;
          _canScrollRight = false;
        });
      }
      return;
    }

    final position = _scrollController.position;
    final isScrollable = position.maxScrollExtent > 0;
    final newLeft = isScrollable && position.pixels > 1;
    final newRight = isScrollable && position.pixels < position.maxScrollExtent - 1;
    if (newLeft != _canScrollLeft || newRight != _canScrollRight) {
      setState(() {
        _canScrollLeft = newLeft;
        _canScrollRight = newRight;
      });
    }
  }

  void _animateScroll(double direction) {
    if (_scrollController.positions.length != 1) return;
    final position = _scrollController.position;
    final delta = direction * position.viewportDimension * widget.scrollAmount;
    final targetScroll = (position.pixels + delta).clamp(0.0, position.maxScrollExtent);
    _scrollController.animateTo(targetScroll, duration: tokens(context).slow, curve: Curves.easeInOut);
  }

  void _scrollLeft() => _animateScroll(-1);

  void _scrollRight() => _animateScroll(1);

  Widget _buildArrowButton({
    required double position,
    required IconData icon,
    required VoidCallback onPressed,
    required bool canScroll,
  }) {
    return Positioned(
      left: position < 0 ? null : position,
      right: position < 0 ? -position : null,
      top: 0,
      bottom: 0,
      child: Center(
        child: AnimatedOpacity(
          opacity: (_isHovering && canScroll) ? 1.0 : 0.0,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeInOut,
          child: IgnorePointer(
            ignoring: !(_isHovering && canScroll),
            child: _NavigationArrow(icon: icon, onPressed: onPressed),
          ),
        ),
      ),
    );
  }

  /// Custom fork: arrow that is visible whenever there is more to scroll to.
  Widget _buildPersistentArrow({
    required bool left,
    required IconData icon,
    required VoidCallback onPressed,
    required bool canScroll,
  }) {
    return Positioned(
      left: left ? 0 : null,
      right: left ? null : 0,
      top: 0,
      bottom: 0,
      child: IgnorePointer(
        ignoring: !canScroll,
        child: AnimatedOpacity(
          opacity: canScroll ? 1.0 : 0.0,
          duration: const Duration(milliseconds: 200),
          child: Center(
            child: _NavigationArrow(icon: icon, onPressed: onPressed, size: 36),
          ),
        ),
      ),
    );
  }

  Widget _buildWithPersistentArrows(Widget child) {
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (_) {
        _updateScrollState();
        return false;
      },
      child: Stack(
        children: [
          // Fade the content out below a visible arrow.
          ShaderMask(
            blendMode: BlendMode.dstIn,
            shaderCallback: (bounds) {
              final fade = bounds.width <= 0 ? 0.0 : (64 / bounds.width).clamp(0.0, 0.4);
              return LinearGradient(
                colors: [
                  _canScrollLeft ? Colors.transparent : Colors.black,
                  Colors.black,
                  Colors.black,
                  _canScrollRight ? Colors.transparent : Colors.black,
                ],
                stops: [0, fade, 1 - fade, 1],
              ).createShader(bounds);
            },
            child: child,
          ),
          _buildPersistentArrow(
            left: true,
            icon: Symbols.chevron_left_rounded,
            onPressed: _scrollLeft,
            canScroll: _canScrollLeft,
          ),
          _buildPersistentArrow(
            left: false,
            icon: Symbols.chevron_right_rounded,
            onPressed: _scrollRight,
            canScroll: _canScrollRight,
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final child = widget.builder(_scrollController);

    if (widget.alwaysShowArrows) return _buildWithPersistentArrows(child);

    // Hover arrows need a mouse; isDesktop(context) is also true on TV where
    // the MouseRegion + scroll-notification machinery is dead weight per row.
    if (!PlatformDetector.isDesktopOS()) {
      return child;
    }

    return MouseRegion(
      onEnter: (_) => setState(() => _isHovering = true),
      onExit: (_) => setState(() => _isHovering = false),
      child: NotificationListener<ScrollMetricsNotification>(
        onNotification: (_) {
          _updateScrollState();
          return false;
        },
        child: Stack(
          children: [
            child,
            _buildArrowButton(
              position: 8,
              icon: Symbols.chevron_left_rounded,
              onPressed: _scrollLeft,
              canScroll: _canScrollLeft,
            ),
            _buildArrowButton(
              position: -8,
              icon: Symbols.chevron_right_rounded,
              onPressed: _scrollRight,
              canScroll: _canScrollRight,
            ),
          ],
        ),
      ),
    );
  }
}

class _NavigationArrow extends StatefulWidget {
  final IconData icon;
  final VoidCallback onPressed;

  final double size;

  const _NavigationArrow({required this.icon, required this.onPressed, this.size = 48});

  @override
  State<_NavigationArrow> createState() => _NavigationArrowState();
}

class _NavigationArrowState extends State<_NavigationArrow> {
  bool _isPressed = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTapDown: (_) => setState(() => _isPressed = true),
        onTapUp: (_) {
          setState(() => _isPressed = false);
          widget.onPressed();
        },
        onTapCancel: () => setState(() => _isPressed = false),
        child: Container(
          width: widget.size,
          height: widget.size,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: Colors.black.withValues(alpha: _isPressed ? 0.9 : 0.7),
            boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.3), blurRadius: 8, spreadRadius: 0)],
          ),
          child: AppIcon(widget.icon, fill: 1, color: Colors.white, size: widget.size * 2 / 3),
        ),
      ),
    );
  }
}
