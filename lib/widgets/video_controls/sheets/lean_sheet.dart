import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../../focus/dpad_navigator.dart';
import '../../../focus/key_event_utils.dart';
import '../../app_icon.dart';
import '../../focusable_list_tile.dart';

/// Custom fork: the look the player's menus share. Narrow, plain rows, and a
/// heading as high as a row in place of the title bar.
class LeanSheet extends StatelessWidget {
  const LeanSheet({super.key, required this.title, required this.child, this.onBack});

  static const width = 440.0;

  final String title;

  /// Leads back to the page before, and is what the back key does here.
  final VoidCallback? onBack;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final onBack = this.onBack;
    final page = SizedBox(
      width: width,
      child: Column(
        mainAxisSize: .min,
        children: [
          LeanHeading(title, onBack: onBack),
          Flexible(child: child),
        ],
      ),
    );
    if (onBack == null) return page;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) =>
          event.logicalKey.isBackKey ? handleBackKeyAction(event, onBack) : KeyEventResult.ignored,
      child: page,
    );
  }
}

/// The heading of a [LeanSheet], or of a column in one.
class LeanHeading extends StatelessWidget {
  const LeanHeading(this.label, {super.key, this.onBack}) : value = null, onChanged = null;

  /// With a switch for all that is below. Off for good without [onChanged].
  const LeanHeading.withSwitch(this.label, {super.key, required bool this.value, required this.onChanged})
    : onBack = null;

  final String label;
  final VoidCallback? onBack;
  final bool? value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final text = Text(
      label,
      style: Theme.of(context).textTheme.titleMedium?.copyWith(fontSize: 18, fontWeight: .bold),
      maxLines: 1,
      overflow: .ellipsis,
    );
    if (value case final value?) {
      return FocusableListTile(
        enabled: onChanged != null,
        title: text,
        trailing: LeanSwitch(value: value, onChanged: onChanged),
        onTap: () => onChanged?.call(!value),
      );
    }
    final heading = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        children: [
          if (onBack != null) ...[const AppIcon(Symbols.arrow_back_rounded, fill: 1), const SizedBox(width: 8)],
          Expanded(child: text),
        ],
      ),
    );
    if (onBack == null) return heading;
    return Semantics(
      button: true,
      label: MaterialLocalizations.of(context).backButtonTooltip,
      child: GestureDetector(behavior: .opaque, onTap: onBack, child: heading),
    );
  }
}

/// The switch at the end of a row that takes the taps for it, and is the one
/// stop for a remote.
class LeanSwitch extends StatelessWidget {
  const LeanSwitch({super.key, required this.value, required this.onChanged});

  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) => ExcludeFocus(
    child: IgnorePointer(
      child: Transform.scale(
        scale: 0.8,
        alignment: .centerRight,
        child: Switch(value: value, onChanged: onChanged),
      ),
    ),
  );
}
