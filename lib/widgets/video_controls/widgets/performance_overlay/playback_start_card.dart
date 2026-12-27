import 'dart:async';

import 'package:flutter/material.dart';

import '../../../../services/playback_start_trace.dart';
import '../../../settings_builder.dart';
import 'phone_debug_card.dart';
import 'tv_debug_card.dart';

/// Custom fork ("Debug" switch): live list of what a playback start is doing,
/// shown over the loading screen. Once the picture is up, the same values move
/// into the performance overlay.
class PlaybackStartCard extends StatefulWidget {
  const PlaybackStartCard({super.key});

  @override
  State<PlaybackStartCard> createState() => _PlaybackStartCardState();
}

class _PlaybackStartCardState extends State<PlaybackStartCard> {
  final _trace = PlaybackStartTrace.instance;
  late final Timer _timer;

  @override
  void initState() {
    super.initState();
    _trace.addListener(_refresh);
    // Lets the running step count up.
    _timer = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (_trace.isRunning) _refresh();
    });
  }

  @override
  void dispose() {
    _timer.cancel();
    _trace.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    return SettingValueBuilder<bool>(
      pref: PlaybackStartTrace.pref,
      builder: (context, enabled, _) {
        if (!enabled || _trace.steps.isEmpty) return const SizedBox.shrink();
        if (PhoneDebugCard.isUsed || TvDebugCard.isUsed) {
          return IgnorePointer(
            child: SafeArea(
              child: Align(
                alignment: Alignment.topLeft,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: PhoneDebugCard(lines: [('Gerade', _trace.steps.last.label)]),
                ),
              ),
            ),
          );
        }
        return IgnorePointer(
          child: SafeArea(
            child: Align(
              alignment: Alignment.topLeft,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: MediaQuery.withNoTextScaling(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.topLeft,
                    child: Container(
                      width: 320,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.8),
                        borderRadius: const BorderRadius.all(Radius.circular(8)),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _line(
                            _trace.failed ? 'Start fehlgeschlagen' : 'Start gesamt',
                            PlaybackStartTrace.format(_trace.total),
                            bold: true,
                          ),
                          const SizedBox(height: 4),
                          for (final (label, time) in _trace.lines) _line(label, time),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _line(String label, String time, {bool bold = false}) => Padding(
    padding: const EdgeInsets.only(bottom: 2),
    child: Row(
      children: [
        Expanded(
          child: Text(
            label,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: bold ? Colors.white : Colors.white70,
              fontSize: 11,
              fontWeight: bold ? FontWeight.w600 : FontWeight.w400,
              decoration: TextDecoration.none,
            ),
          ),
        ),
        const SizedBox(width: 12),
        Text(
          time,
          style: TextStyle(
            color: Colors.white,
            fontSize: 11,
            fontWeight: bold ? FontWeight.w600 : FontWeight.w500,
            fontFamily: 'monospace',
            decoration: TextDecoration.none,
          ),
        ),
      ],
    ),
  );
}
