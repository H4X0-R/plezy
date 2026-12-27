import 'package:flutter/material.dart';

import '../../../../services/custom_updater.dart' show customBuildNumber;
import '../../../../services/playback_start_trace.dart';
import '../../../../utils/platform_detector.dart';

/// Custom fork ("Debug" switch): the card for TVs. It takes the whole width
/// and says less, so it can be read from the sofa and in a photo: the steps of
/// the start on the left, what explains them on the right.
class TvDebugCard extends StatelessWidget {
  const TvDebugCard({super.key, required this.video, required this.audio, required this.dropped});

  static bool get isUsed => PlatformDetector.isTV();

  final String video;
  final String audio;
  final String dropped;

  /// Shorter steps explain nothing.
  static const _shortestStep = Duration(milliseconds: 5);

  @override
  Widget build(BuildContext context) {
    final trace = PlaybackStartTrace.instance;
    final facts = Map.fromEntries(trace.facts.map((fact) => MapEntry(fact.$1, fact.$2)));
    final pauses = [
      for (final (label, value) in trace.facts)
        if (label.startsWith(PlaybackStartTrace.pauseLabel)) value,
    ];
    return LayoutBuilder(
      // Shrinks the card only where it would be cut off.
      builder: (context, constraints) => FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.topLeft,
        child: Container(
          width: constraints.hasBoundedWidth ? constraints.maxWidth : 900,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.85),
            borderRadius: const BorderRadius.all(Radius.circular(8)),
          ),
          child: Row(
            crossAxisAlignment: .start,
            children: [
              if (trace.steps.isNotEmpty) ...[
                Expanded(
                  flex: 2,
                  child: _column([
                    Text(
                      '${trace.failed ? 'Start fehlgeschlagen' : 'Start gesamt'}: '
                      '${PlaybackStartTrace.format(trace.total)}',
                      style: _style.copyWith(fontSize: 22, fontWeight: .w700),
                    ),
                    for (final (label, time) in trace.stepsFrom(_shortestStep)) _line(label, time),
                    if (facts['Bild sichtbar nach'] case final picture?)
                      _line('Bild / Ton da nach', '$picture / ${facts['Ton bereit nach'] ?? '?'}'),
                  ]),
                ),
                const SizedBox(width: 24),
              ],
              Expanded(
                flex: 3,
                child: _column([
                  _line('Build $customBuildNumber', _shortened(facts['Gestartet'] ?? '')),
                  if (facts['Vorgewärmt'] case final warm?) _line('Vorgewärmt', warm.split(' (').first),
                  if (facts['Player vorgeladen'] case final loaded?)
                    _line('Player vorgeladen', '$loaded, auf Vorrat: ${facts['Player auf Vorrat'] ?? 'nein'}'),
                  if (facts['Datei'] case final file?) _line('Datei', file),
                  _line('Video / Ton', '$video / $audio'),
                  _line('Verworfene Bilder', dropped),
                  if (facts['App stand still'] case final stalls?) _line('App stand still bei', stalls),
                  if (pauses.isNotEmpty) const SizedBox(height: 4),
                  for (final pause in pauses)
                    Text(pause, maxLines: 1, overflow: .ellipsis, style: _style.copyWith(fontSize: 13, height: 1.35)),
                ]),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// "Startseite, 1. Start": a TV has no other way to stand.
  static String _shortened(String started) =>
      started.replaceFirst('Querformat, ', '').replaceFirst(' seit App-Öffnung', '');

  Widget _column(List<Widget> children) => Column(crossAxisAlignment: .start, mainAxisSize: .min, children: children);

  Widget _line(String label, String value) => Padding(
    padding: const EdgeInsets.only(top: 3),
    child: Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: '$label: ',
            style: const TextStyle(color: Colors.white70),
          ),
          TextSpan(
            text: value,
            style: const TextStyle(fontWeight: .w600),
          ),
        ],
      ),
      maxLines: 2,
      overflow: .ellipsis,
      style: _style,
    ),
  );

  static const _style = TextStyle(color: Colors.white, fontSize: 15, height: 1.2, decoration: TextDecoration.none);
}
