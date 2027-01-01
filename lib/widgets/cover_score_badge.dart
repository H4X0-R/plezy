import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../media/media_item.dart';
import '../services/cover_scores.dart';
import '../utils/provider_extensions.dart';
import 'app_icon.dart';
import 'cover_pill.dart';

/// Custom fork: the score at the top left of a cover, "★ 6.5" for a film and
/// "★ 4.2–7.8" for a collection. Goes into the [Stack] of the cover.
class CoverScoreBadge extends StatefulWidget {
  const CoverScoreBadge({super.key, required this.item, this.isOffline = false});

  final MediaItem item;
  final bool isOffline;

  @override
  State<CoverScoreBadge> createState() => _CoverScoreBadgeState();
}

class _CoverScoreBadgeState extends State<CoverScoreBadge> {
  static const _inset = 5.0;

  /// Left free for the watched mark at the top right.
  static const _besides = 34.0;

  CoverScore? _score;

  @override
  void initState() {
    super.initState();
    CoverScores.instance.revision.addListener(_read);
    _score = _look();
  }

  @override
  void didUpdateWidget(covariant CoverScoreBadge oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.item, widget.item) && oldWidget.isOffline == widget.isOffline) return;
    if (oldWidget.item.globalKey != widget.item.globalKey) CoverScores.instance.gone(oldWidget.item, this);
    _score = _look();
  }

  @override
  void dispose() {
    CoverScores.instance.revision.removeListener(_read);
    CoverScores.instance.gone(widget.item, this);
    super.dispose();
  }

  CoverScore? _look() => CoverScores.instance.scoreOf(
    widget.item,
    context.getMediaClientForItemOrNull(widget.item, isOffline: widget.isOffline),
    cover: this,
  );

  void _read() {
    final score = _look();
    if (score != _score) setState(() => _score = score);
  }

  @override
  Widget build(BuildContext context) {
    final label = _score?.label;
    if (label == null) return const SizedBox.shrink();
    return Positioned(
      top: _inset,
      left: _inset,
      right: _besides,
      child: Align(
        alignment: Alignment.topLeft,
        heightFactor: 1,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: CoverPill(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const AppIcon(Symbols.star_rounded, fill: 1, color: CoverPill.yellow, size: 14),
                const SizedBox(width: 3),
                Text(
                  label,
                  maxLines: 1,
                  softWrap: false,
                  textScaler: TextScaler.noScaling,
                  style: const TextStyle(
                    color: CoverPill.yellow,
                    fontSize: 12,
                    height: 1.1,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
