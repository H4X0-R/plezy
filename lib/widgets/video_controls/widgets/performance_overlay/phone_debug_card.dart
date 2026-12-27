import 'dart:math' as math;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../../../services/playback_start_trace.dart';
import '../../../../utils/platform_detector.dart';
import '../../../../widgets/app_icon.dart';

/// Custom fork ("Debug" switch): the card for Android phones and tablets. The
/// start time is as large as the duration in the player, below it are only a
/// few [lines] in slightly smaller type. Everything else is in the copied text.
class PhoneDebugCard extends StatelessWidget {
  const PhoneDebugCard({super.key, required this.lines, this.onCopy, this.copied = false});

  /// Whether this device shows this card instead of the full lists.
  static bool get isUsed => defaultTargetPlatform == TargetPlatform.android && !PlatformDetector.isTV();

  final List<(String, String)> lines;

  /// Null hides the button.
  final VoidCallback? onCopy;

  /// Shows a tick instead of the copy symbol.
  final bool copied;

  static const double _maxWidth = 400;

  @override
  Widget build(BuildContext context) {
    final trace = PlaybackStartTrace.instance;
    final hasStart = trace.steps.isNotEmpty;
    return LayoutBuilder(
      // Shrinks the card only where it would be cut off.
      builder: (context, constraints) => FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.topLeft,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: math.min(constraints.maxWidth, _maxWidth)),
          child: Stack(
            children: [
              // Only the button takes taps.
              Positioned.fill(
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.8),
                      borderRadius: const BorderRadius.all(Radius.circular(8)),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                child: Column(
                  crossAxisAlignment: .start,
                  mainAxisSize: .min,
                  children: [
                    if (hasStart)
                      Row(
                        mainAxisSize: .min,
                        children: [
                          IgnorePointer(child: _buildTotal(trace)),
                          if (onCopy != null) _buildCopyButton(),
                        ],
                      ),
                    for (final (label, value) in lines) IgnorePointer(child: _buildLine(label, value)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTotal(PlaybackStartTrace trace) => Text(
    '${trace.failed ? 'Start fehlgeschlagen' : 'Start gesamt'}: ${PlaybackStartTrace.format(trace.total)}',
    style: _style.copyWith(
      // Like the duration below the title and next to the timeline.
      fontSize: 14,
      fontWeight: .w600,
      // Keeps the running number from trembling.
      fontFeatures: const [FontFeature.tabularFigures()],
    ),
  );

  Widget _buildCopyButton() => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onTap: onCopy,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: AppIcon(
        copied ? Symbols.check_rounded : Symbols.content_copy_rounded,
        fill: 1,
        color: copied ? Colors.greenAccent : Colors.white,
        size: 18,
      ),
    ),
  );

  Widget _buildLine(String label, String value) => Padding(
    padding: const EdgeInsets.only(top: 2),
    child: Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: '$label: ',
            style: const TextStyle(color: Colors.white70),
          ),
          TextSpan(
            text: value,
            style: const TextStyle(fontWeight: .w500),
          ),
        ],
      ),
      maxLines: 2,
      overflow: .ellipsis,
      style: _style,
    ),
  );

  static const _style = TextStyle(color: Colors.white, fontSize: 12, height: 1.2, decoration: TextDecoration.none);
}
