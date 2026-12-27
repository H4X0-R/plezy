import 'dart:async';
import 'dart:developer' show Timeline;
import 'dart:ui' show FramePhase;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

import '../utils/log_redaction_manager.dart';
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

  /// What the times alone do not tell: the file, whether it was warm, the
  /// decoder in use. Labels are unique.
  final List<(String, String)> facts = [];
  final List<(Duration, String)> _playerLog = [];
  int _playerLogDropped = 0;
  static const int _maxPlayerLogLines = 200;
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
    facts.clear();
    _playerLog.clear();
    _playerLogDropped = 0;
    _shaders = 0;
    _shaderMs = 0;
    _clock = clock ?? (Stopwatch()..start());
    _total = null;
    _failed = false;
    _running = true;
    if (wantsPlayerLog) _watchFrames();
    _notify();
  }

  // Frames the app itself took long to build: until they are done, neither
  // commands to the player nor its answers get through.
  static const int _slowBuildMs = 12;
  final List<String> _slowFrames = [];
  int _beganAtMicros = 0;
  bool _watchingFrames = false;

  void _watchFrames() {
    _slowFrames.clear();
    _beganAtMicros = Timeline.now - _clock.elapsedMicroseconds;
    if (_watchingFrames) return;
    _watchingFrames = true;
    SchedulerBinding.instance.addTimingsCallback(_onFrames);
  }

  void _onFrames(List<FrameTiming> timings) {
    for (final timing in timings) {
      final start = (timing.timestampInMicroseconds(FramePhase.buildStart) - _beganAtMicros) ~/ 1000;
      final build = timing.buildDuration.inMilliseconds;
      final total = _total;
      if (start < 0 || build < _slowBuildMs || (total != null && start > total.inMilliseconds)) continue;
      _slowFrames.add('bei $start ms: $build ms');
    }
    if (_slowFrames.isNotEmpty) note('App baut Oberfläche', _slowFrames.join(', '));
  }

  /// Timings arrive up to a second late.
  void _unwatchFramesSoon() {
    if (!_watchingFrames) return;
    Timer(const Duration(seconds: 2), () {
      if (_running || !_watchingFrames) return;
      _watchingFrames = false;
      SchedulerBinding.instance.removeTimingsCallback(_onFrames);
    });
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

  /// Adds a fact, or replaces the one with the same [label].
  void note(String label, String value) {
    final index = facts.indexWhere((fact) => fact.$1 == label);
    if (index < 0) {
      facts.add((label, value));
    } else {
      facts[index] = (label, value);
    }
    _notify();
  }

  /// [note], unless a newer start took over since [run] was read.
  void noteOf(int run, String label, String value) {
    if (run == _run) note(label, value);
  }

  /// Whether the player should be asked for its detailed log during a start.
  static bool get wantsPlayerLog => SettingsService.instanceOrNull?.read(pref) ?? false;

  /// Puts something the app did between the lines of the player.
  void mark(String text) => playerLog('app', text);

  /// Keeps a line the player logged during the start, for [report].
  void playerLog(String prefix, String text) {
    if (!_running || !wantsPlayerLog || _isNoise(prefix, text)) return;
    // The start counts as over once both are there.
    if (prefix == 'cplayer') {
      if (text.startsWith('first video frame after restart shown')) note('Bild sichtbar nach', format(_clock.elapsed));
      if (text.startsWith('audio ready')) note('Ton bereit nach', format(_clock.elapsed));
    }
    if (_shaderTime.firstMatch(text) case final match?) {
      _shaders++;
      _shaderMs += double.parse(match.group(1)!);
      note('Shader neu gebaut', '$_shaders Schritte, ${_shaderMs.round()} ms (nächstes Mal aus dem Cache)');
    }
    if (_playerLog.length >= _maxPlayerLogLines) {
      _playerLogDropped++;
      return;
    }
    // The text is made to be shared: no addresses, no tokens.
    var line = LogRedactionManager.redact(text.trim().replaceAllMapped(_url, (match) => _shortUrl(match.group(0)!)));
    if (line.length > 160) line = '${line.substring(0, 160)}…';
    _playerLog.add((_clock.elapsed, '$prefix: $line'));
  }

  /// Only what takes over 10 ms is logged; a cached shader is far below.
  static final RegExp _shaderTime = RegExp(r'^Spent ([\d.]+) ms (?:compiling shader|translating |generating shader)');
  int _shaders = 0;
  double _shaderMs = 0;

  static final RegExp _url = RegExp(r'[a-z][a-z0-9+.-]*://\S+', caseSensitive: false);

  /// "https://…/library/parts": enough to tell the video from a subtitle.
  static String _shortUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return '<url>';
    // The player's address for what was read ahead (StartCache).
    if (uri.host == '127.0.0.1') return '<Speicher>';
    return '${uri.scheme}://…/${uri.pathSegments.take(2).join('/')}';
  }

  static const _quietPrefixes = {
    'af',
    'vf',
    'osd',
    'input',
    'clipboard',
    'auto_profiles',
    'autoconvert',
    'swresample',
    'display-tags',
  };
  static const _quietStarts = [
    'Set property',
    'Setting option',
    'Run command',
    'Running hook',
    'Failed sending hook',
    'Codec list',
    'User filter list',
    'Configuration',
    'List of enabled features',
    'Channel layouts',
    'FFmpeg library versions',
    'Default edition',
    'New edition',
    'GL_',
    'Loaded extension',
    'Detected GLES',
    'Using container aspect ratio',
    'Could not set AVOption tls_verify',
    'AO: Description',
    'VO: Description',
    '- ',
  ];

  /// Lines that say nothing about where the time went. Lists are indented.
  static bool _isNoise(String prefix, String text) =>
      text.trim().isEmpty ||
      text.startsWith('  ') ||
      _quietPrefixes.contains(prefix) ||
      _quietStarts.any(text.trimLeft().startsWith);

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
    _unwatchFramesSoon();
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
    if (facts.isNotEmpty) '',
    for (final (label, value) in facts) '$label: $value',
    if (_playerLog.isNotEmpty) ...[
      '',
      'Player-Protokoll (ms seit Start):',
      for (final (at, line) in _playerLog) '${at.inMilliseconds} $line',
      if (_playerLogDropped > 0) '… $_playerLogDropped weitere Zeilen',
    ],
  ].join('\n');
}
