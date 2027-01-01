import 'package:flutter/material.dart';

import 'cover_pill.dart';

/// Unwatched-episode count chip shown in the top-right corner of poster
/// cards. A [CoverPill] that keeps its width for 1–2 digit counts and widens
/// beyond that; counts above 999 render as "999+" so the label stays on one
/// line (#1310).
class UnwatchedCountBadge extends StatelessWidget {
  final int count;
  final double size;
  final double fontSize;

  const UnwatchedCountBadge({super.key, required this.count, this.size = 22, this.fontSize = 12});

  @override
  Widget build(BuildContext context) {
    return CoverPill(
      height: size,
      minWidth: size * 1.3,
      padding: size * 0.25,
      child: Text(
        count > 999 ? '999+' : '$count',
        maxLines: 1,
        softWrap: false,
        style: TextStyle(color: Colors.white, fontSize: fontSize, height: 1.1, fontWeight: .bold),
      ),
    );
  }
}
