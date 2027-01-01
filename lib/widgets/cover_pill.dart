import 'package:flutter/material.dart';

/// Custom fork: the dark pill with a thin grey edge that everything on a cover
/// sits in: score, watched mark and number of unwatched episodes.
class CoverPill extends StatelessWidget {
  const CoverPill({super.key, required this.child, this.height = 22, this.minWidth = 0, this.padding = 7});

  static const background = Color(0xD1000000);
  static const edge = Color(0x24FFFFFF);
  static const yellow = Color(0xFFFDC700);

  final Widget child;
  final double height;
  final double minWidth;
  final double padding;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: height,
      constraints: BoxConstraints(minWidth: minWidth),
      padding: EdgeInsets.symmetric(horizontal: padding),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(height / 2),
        border: Border.all(color: edge),
      ),
      // Shrinks the pill to its content; a Container alignment would fill the
      // loose width of the Stack instead.
      child: Center(widthFactor: 1, child: child),
    );
  }
}
