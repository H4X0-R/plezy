import 'dart:async';
import 'dart:convert' show LineSplitter;
import 'dart:developer' show Timeline;
import 'dart:math' as math;
import 'dart:ui' show FramePhase;

import 'package:collection/collection.dart' show mergeSort;
import 'package:flutter/foundation.dart' hide mergeSort;
import 'package:flutter/scheduler.dart';

import '../utils/log_redaction_manager.dart';
import '../utils/platform_detector.dart';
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
  bool _abandoned = false;
  bool _showTotal = true;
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
  /// when that step already began earlier. [showTotal] is off where the time
  /// says nothing, see [shortTotal].
  void begin(String label, {Stopwatch? clock, bool showTotal = true}) {
    _run++;
    _showTotal = showTotal;
    _abandoned = false;
    steps
      ..clear()
      ..add(PlaybackTraceStep(label, Duration.zero));
    background.clear();
    facts.clear();
    _playerLog.clear();
    _playerLogDropped = 0;
    _clock = clock ?? (Stopwatch()..start());
    _total = null;
    _failed = false;
    _running = true;
    if (wantsPlayerLog) _watchFrames();
    _watchStalls();
    _notify();
  }

  /// On a TV the text cannot be copied, so what it would tell about pauses is
  /// among the facts, to be photographed.
  static bool get _showsPauses => PlatformDetector.isTV();

  // Moments in which nothing in the app moved. They include the platform's own
  // work on the main thread, which no other measurement here sees.
  static const Duration _stallTick = Duration(milliseconds: 5);
  static const int _stallMs = 30;
  final List<String> _stalls = [];
  Timer? _stallTimer;
  Duration _lastStallTick = Duration.zero;

  void _watchStalls() {
    _stallTimer?.cancel();
    _stallTimer = null;
    _stalls.clear();
    if (!wantsPlayerLog || !_showsPauses) return;
    _lastStallTick = _clock.elapsed;
    _stallTimer = Timer.periodic(_stallTick, (_) => _checkStall());
  }

  void _checkStall() {
    final at = _clock.elapsed;
    final stall = at - _lastStallTick;
    if (stall.inMilliseconds >= _stallMs) {
      _stalls.add('${_lastStallTick.inMilliseconds}: ${stall.inMilliseconds} ms');
    }
    _lastStallTick = at;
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

  /// Whether starts are measured in detail, with the player's own log, and sent
  /// to the home server.
  static bool get wantsPlayerLog {
    final settings = SettingsService.instanceOrNull;
    return settings != null && (settings.read(SettingsService.measureStartTimes) || settings.read(pref));
  }

  /// "408 ms" for the start just finished, to stand beside the clock.
  String? get shortTotal {
    final total = _total;
    return total == null || _failed || !_showTotal || !wantsPlayerLog ? null : '${total.inMilliseconds} ms';
  }

  /// Puts something the app did between the lines of the player.
  void mark(String text) {
    if (_running && wantsPlayerLog) _keep(_clock.elapsed, 'app', text);
  }

  void _keep(Duration at, String prefix, String text) => _playerLog.add((at, '$prefix: ${_clean(text, 160)}'));

  /// The text is made to be shared: no addresses, no tokens.
  static String _clean(String text, int maxLength) {
    final line = LogRedactionManager.redact(
      text
          .trim()
          .replaceFirst(_requestHeaders, 'http-header-fields…')
          .replaceAllMapped(_url, (match) => _shortUrl(match.group(0)!)),
    );
    return line.length > maxLength ? '${line.substring(0, maxLength)}…' : line;
  }

  /// Takes over what the player wrote into its own log file during the start
  /// with number [run]. Its lines carry the player's clock, which is exact
  /// where lines sent to the app arrive in batches whenever the app is busy.
  /// [setAt] is when, on this clock, the player was told to set the property
  /// [mark]; the line about it ties both clocks together.
  void importPlayerLog(int run, String text, {required Duration setAt, String mark = 'log-file'}) {
    if (run != _run) return;
    var lines = [
      for (final raw in const LineSplitter().convert(text))
        if (_logLine.firstMatch(raw) case final match?)
          (
            micros: (double.parse(match.group(1)!) * 1000000).round(),
            detail: match.group(2) == 'd' || match.group(2) == 't',
            prefix: match.group(3)!,
            text: match.group(4)!,
          ),
    ];
    final anchorIndex = lines.indexWhere((line) => line.text.startsWith('Set property: $mark'));
    if (anchorIndex < 0) return;
    final anchor = lines[anchorIndex];
    // Before it the player only stood ready.
    if (mark != 'log-file') lines = lines.sublist(anchorIndex);
    Duration at(int micros) => setAt + Duration(microseconds: micros - anchor.micros);

    // The log goes on for a while when the sound joins the running picture.
    final shown = lines.indexWhere((line) => line.text.startsWith('playback restart complete'));
    final settled = shown < 0 ? null : lines[shown].micros + _settleMicros;

    final kept = <int>[];
    Duration? picture;
    Duration? sound;
    Duration? joined;
    var shaders = 0;
    var shaderMs = 0.0;
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (_shaderTime.firstMatch(line.text) case final match?) {
        shaders++;
        shaderMs += double.parse(match.group(1)!);
      }
      if (line.prefix == 'cplayer') {
        // Only the first of each: they come again with a seek.
        // With `video-latency-hacks` mpv only says the second.
        if (picture == null &&
            (line.text.startsWith('first video frame after restart shown') ||
                line.text.startsWith('playback restart complete'))) {
          picture = at(line.micros);
        }
        if (sound == null && line.text.startsWith('audio ready')) sound = at(line.micros);
        if (joined == null && line.text.startsWith('audio joins the video')) {
          final hold = int.tryParse(_heardIn.firstMatch(line.text)?.group(1) ?? '') ?? 0;
          joined = at(line.micros) + Duration(milliseconds: hold);
        }
      }
      if (settled != null && line.micros > settled) {
        if (_tellsOfSound(line.prefix, line.text)) kept.add(i);
        continue;
      }
      // Details only around a pause: they tell what it was spent on.
      final pause =
          (i > 0 && line.micros - lines[i - 1].micros >= _pauseMicros) ||
          (i + 1 < lines.length && lines[i + 1].micros - line.micros >= _pauseMicros);
      if (pause || (!line.detail && !_isNoise(line.prefix, line.text))) kept.add(i);
    }
    if (picture != null) note('Bild sichtbar nach', format(picture));
    if (joined ?? sound case final heard?) note('Ton bereit nach', format(heard));
    if (shaders > 0) {
      note('Shader neu gebaut', '$shaders Schritte, ${shaderMs.round()} ms (nächstes Mal aus dem Cache)');
    }
    _playerLogDropped = math.max(0, kept.length - _maxPlayerLogLines);
    for (final index in kept.take(_maxPlayerLogLines)) {
      final line = lines[index];
      _keep(at(line.micros), line.prefix, line.text);
    }
    if (_showsPauses) {
      final pauses = [
        for (var i = 1; i < (shown < 0 ? lines.length : shown + 1); i++)
          if (lines[i].micros - lines[i - 1].micros >= _longPauseMicros) i,
      ]..sort((a, b) => (lines[b].micros - lines[b - 1].micros).compareTo(lines[a].micros - lines[a - 1].micros));
      final longest = pauses.take(_maxPauses).toList()..sort();
      for (final (index, i) in longest.indexed) {
        final before = lines[i - 1];
        final after = lines[i];
        note(
          '$pauseLabel ${index + 1}',
          '${at(before.micros).inMilliseconds}–${at(after.micros).inMilliseconds} ms: '
              '${_clean('${before.prefix}: ${before.text}', 34)} → ${_clean('${after.prefix}: ${after.text}', 34)}',
        );
      }
    }
    // Stable, so lines of the same moment keep their order.
    mergeSort(_playerLog, compare: (a, b) => a.$1.compareTo(b.$1));
    _notify();
  }

  /// "[   0.207][v][cplayer] text", as in mpv's --log-file.
  static final RegExp _logLine = RegExp(r'^\[ *([\d.]+)\]\[(\w)\]\[([^\]]+)\] ?(.*)$');
  static const int _pauseMicros = 8000;
  static const int _settleMicros = 100000;
  static const int _longPauseMicros = 12000;
  static const int _maxPauses = 7;

  /// The facts about pauses begin with this.
  static const String pauseLabel = 'Player-Pause';

  static final RegExp _shaderTime = RegExp(r'^Spent ([\d.]+) ms (?:compiling shader|translating |generating shader)');

  /// Request headers hold the token, on a TV all in one line.
  static final RegExp _requestHeaders = RegExp(r'http-header-fields.*');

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
    'global',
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
    '[',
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
    'FFmpeg version',
    'libplacebo version',
    'mpv v',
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

  /// How the sound came to a picture that was running already.
  static bool _tellsOfSound(String prefix, String text) => prefix.startsWith('ao')
      ? !text.startsWith('  ')
      : prefix == 'cplayer' && (_soundWords.any(text.contains)) && !_isNoise(prefix, text);

  /// A Dolby output plays nothing at first, which the player reckons with.
  static final _heardIn = RegExp(r'to be heard in (\d+) ms');
  static const _soundWords = ['audio', 'AO:', 'Audio'];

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

  /// The player closed before the first picture of the start with number [run]:
  /// nothing to show and nothing to send.
  void abandonOf(int run) {
    if (run != _run || !_running) return;
    _abandoned = true;
    fail();
  }

  bool get abandoned => _abandoned;

  void _stop({required bool failed}) {
    if (!_running) return;
    _running = false;
    _failed = failed;
    _total = _clock.elapsed;
    if (steps.isNotEmpty) steps.last.end = _total;
    if (_stallTimer != null) {
      _stallTimer!.cancel();
      _stallTimer = null;
      _checkStall();
      note('App stand still', _stalls.isEmpty ? 'nein' : _stalls.join(', '));
    }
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

  /// The finished steps that took at least [shortest].
  List<(String, String)> stepsFrom(Duration shortest) => [
    for (final step in steps)
      if (step.end case final end? when end - step.start >= shortest) (step.label, format(end - step.start)),
  ];

  /// Label and duration of the step that took longest, once the start is over.
  (String, String)? get longestStep {
    if (_running) return null;
    PlaybackTraceStep? longest;
    var time = Duration.zero;
    for (final step in steps) {
      final took = (step.end ?? total) - step.start;
      if (took <= time) continue;
      longest = step;
      time = took;
    }
    return longest == null ? null : (longest.label, format(time));
  }

  /// The whole list as text, for the clipboard. [details] are lines about the
  /// playback at this moment.
  String report({required String heading, List<String> details = const []}) => [
    heading,
    '${_failed ? 'Start fehlgeschlagen' : 'Start gesamt'}: ${format(total)}',
    for (final (label, time) in lines) '$label: $time',
    if (facts.isNotEmpty) '',
    for (final (label, value) in facts) '$label: $value',
    if (details.isNotEmpty) ...['', 'Werte beim Kopieren:', ...details],
    if (_playerLog.isNotEmpty) ...[
      '',
      'Player-Protokoll (ms seit Start):',
      for (final (at, line) in _playerLog) '${at.inMilliseconds} $line',
      if (_playerLogDropped > 0) '… $_playerLogDropped weitere Zeilen',
    ],
  ].join('\n');
}
