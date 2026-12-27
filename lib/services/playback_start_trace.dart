import 'dart:async';

import 'package:flutter/foundation.dart';

import 'settings_service.dart';

/// One measured step of a playback start.
class PlaybackTraceStep {
  PlaybackTraceStep(this.label, this.start);

  final String label;
  final Duration start;
  Duration? end;
}

/// Custom fork ("Debug" switch): records what happens between pressing play
/// and the first picture, and how long each step takes.
///
/// [steps] follow one another without gaps, so together they are [total].
/// [background] requests run alongside them. Recording is always on because it
/// costs next to nothing; only showing it depends on the switch.
class PlaybackStartTrace extends ChangeNotifier {
  PlaybackStartTrace._();

  static final PlaybackStartTrace instance = PlaybackStartTrace._();

  /// The switch in the settings and in the player.
  static const pref = SettingsService.showPerformanceOverlay;

  final List<PlaybackTraceStep> steps = [];
  final List<PlaybackTraceStep> background = [];
  Stopwatch _clock = Stopwatch();
  bool _running = false;
  bool _failed = false;
  bool _notifyScheduled = false;
  Duration? _total;

  /// Grows with every start, so a late signal of an older one can be told.
  int get run => _run;
  int _run = 0;

  bool get isRunning => _running;
  bool get failed => _failed;
  Duration get now => _clock.elapsed;

  /// Time until the first picture; still growing while [isRunning].
  Duration get total => _total ?? _clock.elapsed;

  /// Starts a new recording with [label] as the step under way. Pass [clock]
  /// when that step already began earlier.
  void begin(String label, {Stopwatch? clock}) {
    _run++;
    steps
      ..clear()
      ..add(PlaybackTraceStep(label, Duration.zero));
    background.clear();
    _clock = clock ?? (Stopwatch()..start());
    _total = null;
    _failed = false;
    _running = true;
    _notify();
  }

  /// Ends the step under way and starts [label].
  void step(String label) {
    if (!_running) return;
    final at = _clock.elapsed;
    if (steps.isNotEmpty) steps.last.end = at;
    steps.add(PlaybackTraceStep(label, at));
    _notify();
  }

  /// [step], unless a newer start took over since [run] was read.
  void stepOf(int run, String label) {
    if (run == _run) step(label);
  }

  /// Times a request that runs alongside the steps.
  Future<T> measure<T>(String label, Future<T> Function() action) async {
    if (!_running) return action();
    final entry = PlaybackTraceStep(label, _clock.elapsed);
    final clock = _clock;
    background.add(entry);
    _notify();
    try {
      return await action();
    } finally {
      entry.end = clock.elapsed;
      _notify();
    }
  }

  /// The first picture is up.
  void finish() => _stop(failed: false);

  void fail() => _stop(failed: true);

  void _stop({required bool failed}) {
    if (!_running) return;
    _running = false;
    _failed = failed;
    _total = _clock.elapsed;
    if (steps.isNotEmpty) steps.last.end = _total;
    _notify();
  }

  // Steps are also reported while widgets build (a screen's initState).
  void _notify() {
    if (_notifyScheduled || !hasListeners) return;
    _notifyScheduled = true;
    scheduleMicrotask(() {
      _notifyScheduled = false;
      notifyListeners();
    });
  }

  /// "85 ms", "1,24 s".
  static String format(Duration value) {
    final ms = value.inMilliseconds;
    if (ms < 1000) return '$ms ms';
    return '${(ms / 1000).toStringAsFixed(2).replaceFirst('.', ',')} s';
  }

  /// Label and duration of every step worth showing. Steps that ended within
  /// the same millisecond only say that a backend reports them together.
  List<(String, String)> get lines => [
    for (final step in steps)
      if (step.end == null || (step.end! - step.start).inMilliseconds > 0)
        (step.label, format((step.end ?? now) - step.start)),
    for (final step in background) ('↳ ${step.label} (parallel)', format((step.end ?? total) - step.start)),
  ];

  /// The whole list as text, for the clipboard.
  String report({required String heading}) => [
    heading,
    '${_failed ? 'Start fehlgeschlagen' : 'Start gesamt'}: ${format(total)}',
    for (final (label, time) in lines) '$label: $time',
  ].join('\n');
}
