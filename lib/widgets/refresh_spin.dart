import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../services/custom_updater.dart';
import 'app_icon.dart';

/// Custom fork: whether a page is being reloaded by hand, for the
/// [RefreshSpinIcon] on its button. Each time also looks for a new build.
class RefreshSpin extends ChangeNotifier implements ValueListenable<bool> {
  int _running = 0;
  bool _disposed = false;

  @override
  bool get value => _running > 0;

  Future<void> run(Future<void> Function() reload) async {
    CustomUpdater.checkOnRefresh();
    if (_running++ == 0) notifyListeners();
    try {
      await reload();
    } finally {
      if (--_running == 0 && !_disposed) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// Custom fork: the refresh icon, turning while [spin] reloads. It always ends
/// on a full turn, so that a fast reload is seen too.
class RefreshSpinIcon extends StatefulWidget {
  const RefreshSpinIcon({super.key, required this.spin, this.size, this.color, this.idle});

  final RefreshSpin spin;
  final double? size;
  final Color? color;

  /// What stands there otherwise, when the button is not only for refreshing.
  final IconData? idle;

  @override
  State<RefreshSpinIcon> createState() => _RefreshSpinIconState();
}

class _RefreshSpinIconState extends State<RefreshSpinIcon> with SingleTickerProviderStateMixin {
  late final AnimationController _turn = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 800),
    // Turns on even where the system cuts animations short; it says "busy".
    animationBehavior: AnimationBehavior.preserve,
  )..addStatusListener(_onTurned);

  @override
  void initState() {
    super.initState();
    widget.spin.addListener(_onSpin);
    _onSpin();
  }

  @override
  void didUpdateWidget(covariant RefreshSpinIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.spin, widget.spin)) return;
    oldWidget.spin.removeListener(_onSpin);
    widget.spin.addListener(_onSpin);
    _onSpin();
  }

  @override
  void dispose() {
    widget.spin.removeListener(_onSpin);
    _turn.dispose();
    super.dispose();
  }

  void _onSpin() {
    if (widget.spin.value && !_turn.isAnimating) unawaited(_turn.forward(from: 0));
  }

  void _onTurned(AnimationStatus status) {
    if (status != AnimationStatus.completed) return;
    if (widget.spin.value) {
      unawaited(_turn.forward(from: 0));
    } else {
      _turn.value = 0;
    }
  }

  @override
  Widget build(BuildContext context) {
    final icon = RotationTransition(
      turns: _turn,
      child: AppIcon(Symbols.refresh_rounded, fill: 1, size: widget.size, color: widget.color),
    );
    final idle = widget.idle;
    if (idle == null) return icon;
    return AnimatedBuilder(
      animation: _turn,
      builder: (context, _) =>
          _turn.isAnimating ? icon : AppIcon(idle, fill: 1, size: widget.size, color: widget.color),
    );
  }
}
