import 'dart:async';
import 'dart:io';
import 'dart:ui' show Size;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:path_provider/path_provider.dart';

import '../media/media_display_criteria.dart';
import '../models/shader_preset.dart';
import '../mpv/font_loader.dart';
import '../mpv/mpv.dart';
import '../mpv/player/player_native.dart';
import '../mpv/player/video_rect_support.dart';
import '../utils/app_logger.dart';
import '../utils/platform_detector.dart';
import 'ambient_lighting_service.dart';
import 'playback_coordinator.dart';
import 'playback_start_trace.dart';
import 'player_presets.dart';
import 'settings_service.dart';
import 'shader_service.dart';
import 'sound_opening.dart';

/// Custom fork, Android TV: a file the spare player is to open ahead, with what
/// the player page is going to open it with.
typedef StandByFile = ({
  Uri address,
  Map<String, String> headers,
  Duration start,
  int? audioTrack,
  int? subtitleTrack,
  MediaDisplayCriteria? video,
});

typedef _TvCore = ({bool hardwareDecoding, String logLevel, double subtitleScale});

/// Custom fork (Windows, Android TV): keeps a player ready while none is in
/// use, on Windows with its video output already set up in the hidden video
/// window. A TV has no such output to set up; there, starting mpv is what
/// takes long.
///
/// Opening Direct3D, its swap chain and the window takes mpv a good part of a
/// start, and the first picture of a kind needs shaders, the driver's own
/// compiled code and the hardware decoder on top. The spare player has the
/// first behind it, and [rehearse] the second: it shows the start of a film
/// once, unseen and without sound, from what was read ahead.
///
/// On a TV it goes further with [standBy]: the film likely to be played next is
/// open up to its first picture, and only has to be let go.
///
/// The player page asks [take] for it and otherwise makes its own. Once a
/// spare has failed, on a TV two in a row, there are no more until the app
/// restarts.
class SparePlayer {
  SparePlayer._();

  static final SparePlayer instance = SparePlayer._();

  /// Time for the page that asked to finish building. A TV has mpv started off
  /// the app's own thread, and the next video may come within seconds.
  /// The app is only just opening the first time.
  Duration get _settle => Duration(milliseconds: onTv ? 400 : (_handedOver == null ? 1200 : 500));

  /// How often and how long to look whether the last video has closed.
  static const _postpone = Duration(milliseconds: 200);
  static const _maxPostponed = 60;
  static const _rehearsalLimit = Duration(seconds: 6);
  static const _patience = Duration(seconds: 3);

  /// How long the picture runs on: some shaders are only built for the frames
  /// after the first, and an effect needs one to be drawn into.
  static const _runOn = Duration(milliseconds: 250);

  /// Lines of the viewer's own mpv config that choose or shape the output.
  /// They are applied by the page, which would set the output up anew.
  static const _outputOptions = {'vo', 'wid', 'force-window'};
  static const _outputOptionGroups = ['gpu-', 'd3d11-', 'opengl-', 'vulkan-', 'angle-'];

  /// A longer pause between two ticks means the computer slept, and that the
  /// output of the spare may be gone.
  static const _tick = Duration(seconds: 20);
  static const _slept = Duration(seconds: 60);

  Player? _player;

  /// Completes once a spare was made, with whether it is in working order.
  Completer<bool>? _ready;
  Timer? _timer;
  int _postponed = 0;
  bool _givenUp = false;
  bool _rehearsing = false;

  /// The change to the player a rehearsal is waiting for.
  Future<void>? _step;

  /// The last player [take] handed over.
  Player? _handedOver;
  Timer? _ticker;
  DateTime _lastTick = DateTime.now();

  /// What [rehearse] has shown on this spare already.
  final Set<String> _rehearsed = {};
  Size _size = Size.zero;
  double _devicePixelRatio = 1;

  /// How the core of a spare on a TV was started; the page needs the same.
  _TvCore? _tvCore;

  static bool get isSupported => rehearses || onTv;

  /// Whether a spare can play unseen.
  static bool get rehearses => !kIsWeb && Platform.isWindows;

  static bool get onTv => debugOnTv ?? (!kIsWeb && Platform.isAndroid && PlatformDetector.isTV());

  @visibleForTesting
  static bool? debugOnTv;

  /// Has a spare ready soon, unless there is one or a video is open. [size] is
  /// the app's window in physical pixels, which the picture will fill.
  void prepare({Size? size, double? devicePixelRatio}) {
    if (!isSupported || _givenUp) return;
    if (size != null) _size = size;
    if (devicePixelRatio != null) _devicePixelRatio = devicePixelRatio;
    if (_ready != null || _size.isEmpty) return;
    _ready = Completer<bool>();
    _postponed = 0;
    _schedule(_ready!, _settle);
  }

  void _schedule(Completer<bool> ready, Duration delay) {
    _timer?.cancel();
    _timer = Timer(delay, () async {
      // The last video may still be closing.
      if (PlaybackCoordinator.instance.hasVideoSession && _postponed++ < _maxPostponed) {
        return _schedule(ready, _postpone);
      }
      final made = !PlaybackCoordinator.instance.hasVideoSession && await _create();
      if (!made && identical(_ready, ready)) _ready = null;
      if (!ready.isCompleted) ready.complete(made);
    });
  }

  Future<bool> _create() async {
    final settings = SettingsService.instanceOrNull;
    if (settings == null) return false;
    if (onTv) return _createOnTv(settings);
    final ownConfig = SettingsService.parseMpvConfigText(settings.read(SettingsService.mpvConfigText));
    if (ownConfig.keys.any((key) => _outputOptions.contains(key) || _outputOptionGroups.any(key.startsWith))) {
      return false;
    }

    final player = _player = Player();
    _rehearsed.clear();
    _watch();
    try {
      final cache = Directory(
        '${(await getApplicationCacheDirectory()).path}${Platform.pathSeparator}mpv_shader_cache',
      );
      await cache.create(recursive: true);
      if (_isGone(player)) return true;
      await player.setProperty('gpu-shader-cache-dir', cache.path);
      await player.setProperty('hdr-enabled', settings.read(SettingsService.enableHDR) ? 'yes' : 'no');
      await player.setProperty('hwdec', settings.read(SettingsService.enableHardwareDecoding) ? 'auto' : 'no');
      await _fillWindow(player);
      if (_isGone(player)) return true;
      // Has mpv set its output up without a file.
      await player.setProperty('force-window', 'yes');
      return true;
    } catch (e, stackTrace) {
      appLogger.w('Spare player not ready', error: e, stackTrace: stackTrace);
      _givenUp = true;
      if (!_isGone(player)) await _discard();
      return false;
    }
  }

  Future<bool> _createOnTv(SettingsService settings) async {
    final core = _tvCoreFor(settings);
    if (core == null) return false;
    final player = PlayerNative(hardwareDecoding: core.hardwareDecoding, visibility: 'hidden');
    _player = player;
    _tvCore = core;
    try {
      // The first call starts the core.
      await player.setLogLevel(core.logLevel);
    } catch (e, stackTrace) {
      appLogger.w('Spare player not ready', error: e, stackTrace: stackTrace);
      _givenUp = true;
      if (!_isGone(player)) await _discard();
      return false;
    }
    if (PlaybackStartTrace.wantsPlayerLog) {
      try {
        // Creating the file stops mpv for 60 ms, which would count as part of
        // the start.
        final log = await startLogFile();
        await player.writeProperty('log-file', log.path);
        player.startLogPath = log.path;
      } catch (e) {
        appLogger.d('Start log not available', error: e);
      }
    }
    // Kept for the page, which would wait for it.
    unawaited(PlayerNative.getHeapSize());
    unawaited(_presetFonts(player));
    // Each takes mpv some milliseconds on a TV, and it opens no file before the
    // last one. Nothing here is waited for: they go out before whatever the
    // page sends.
    for (final (name, value) in playerPresets(settings)) {
      player.preset(name, value);
    }
    if (settings.read(SettingsService.audioPassthrough)) {
      unawaited(
        player
            .presetPassthrough(unless: () => _isGone(player))
            .catchError((Object e) => appLogger.d('Passthrough not preset', error: e)),
      );
    }
    return true;
  }

  /// As [Player.configureSubtitleFonts] does for the page.
  Future<void> _presetFonts(PlayerNative player) async {
    try {
      final directory = await SubtitleFontLoader.loadSubtitleFont();
      // Taken meanwhile: the page sets them itself.
      if (directory == null || _isGone(player)) return;
      player.preset('sub-fonts-dir', directory);
      player.preset('sub-font', SubtitleFontLoader.fontName);
    } catch (e) {
      appLogger.d('Subtitle fonts not preset', error: e);
    }
  }

  /// Where a player writes its log during a start ("Debug" switch). Another
  /// file than the last few starts, which may still be in use. Whatever an app
  /// that was killed left behind goes, as it names addresses and the token.
  static Future<File> startLogFile() async {
    final number = _startLogs++;
    final folder = await getApplicationCacheDirectory();
    if (number == 0) {
      await for (final old in folder.list()) {
        if (old is File && _startLogName.hasMatch(old.path)) await old.delete().catchError((Object _) => old);
      }
    }
    return File('${folder.path}${Platform.pathSeparator}mpv_start_${number % 8}.log');
  }

  static int _startLogs = 0;
  static final RegExp _startLogName = RegExp(r'mpv_start(_\d+)?\.log$');

  /// Null while ExoPlayer is the player.
  static _TvCore? _tvCoreFor(SettingsService settings) => settings.read(SettingsService.useExoPlayer)
      ? null
      : (
          hardwareDecoding: settings.read(SettingsService.enableHardwareDecoding),
          logLevel: settings.read(SettingsService.enableDebugLogging) ? 'v' : 'warn',
          subtitleScale: settings.read(SettingsService.subtitleRenderResolution).androidRenderScale,
        );

  /// Whether the spare is one the page could have made itself just now.
  Future<bool> _fitsTv(Player player) async {
    final settings = SettingsService.instanceOrNull;
    if (settings == null || player is! PlayerNative || _tvCoreFor(settings) != _tvCore) return false;
    return player.hasNativeCore().timeout(_patience, onTimeout: () => false);
  }

  /// Gives the picture the place it will have, so it need not change then.
  Future<void> _fillWindow(Player player) async {
    if (player is! VideoRectSupport) return;
    await player.setVideoRect(
      left: 0,
      top: 0,
      right: _size.width.ceil(),
      bottom: _size.height.ceil(),
      devicePixelRatio: _devicePixelRatio,
    );
  }

  /// Makes a new spare when the computer has slept.
  void _watch() {
    _ticker?.cancel();
    _lastTick = DateTime.now();
    _ticker = Timer.periodic(_tick, (_) {
      final slept = _hasSlept;
      _lastTick = DateTime.now();
      if (!slept || _player == null || !(_ready?.isCompleted ?? false)) return;
      unawaited(_discard().then((_) => prepare()));
    });
  }

  bool get _hasSlept => DateTime.now().difference(_lastTick) > _slept;

  bool _isGone(Player player) => !identical(_player, player);

  /// What [standBy] is there for, and whether it got there; for [standByNote].
  String? _standsFor;
  String? _refusal;
  DateTime? _standsSince;
  Duration? _standsAfter;
  int _standByWish = 0;
  bool _standByOpens = false;
  bool _videoComes = false;
  Timer? _standByTimer;
  AppLifecycleListener? _lifecycle;

  /// Starts from standing by that took long or came to nothing, in a row.
  int _badStandBys = 0;

  /// Nobody is waiting for it any more by then, and it holds memory.
  static const _standByLasts = Duration(minutes: 10);
  static const _standByPatience = Duration(seconds: 6);

  /// A start from there that takes longer was not worth it.
  static const _standByWorth = Duration(milliseconds: 1200);

  /// Why no file stands by on this TV, null when one may.
  String? _standByObstacle() {
    final settings = SettingsService.instanceOrNull;
    if (settings == null || _givenUp) return 'kein Player auf Vorrat';
    if (!settings.read(SettingsService.filmStandsBy)) return 'ausgeschaltet';
    if (_badStandBys >= 2) return 'zweimal langsam';
    // These have the page open the file paused.
    if (settings.read(SettingsService.matchContentFrameRate) || settings.read(SettingsService.matchContentResolution)) {
      return 'Bildrate wird angepasst';
    }
    // Written by the page, once the file would be open.
    if (SettingsService.parseMpvConfigText(settings.read(SettingsService.mpvConfigText)).isNotEmpty) {
      return 'eigene mpv-Einstellungen';
    }
    return PlaybackCoordinator.instance.hasVideoSession ? 'Video läuft' : null;
  }

  /// Has the spare open what [file] says, up to the first picture, unseen and
  /// silent. [key] names it: the same one again changes nothing.
  Future<void> standBy(String key, Future<StandByFile?> Function() file) async {
    if (!onTv || _videoComes) return;
    if (_standsFor == key && isStandingBy) return;
    unawaited(endStandBy());
    final wish = ++_standByWish;
    _standsFor = key;
    _refusal = _standByObstacle();
    if (_refusal != null) return;
    _refusal = 'noch nicht so weit';
    bool stale() => wish != _standByWish;
    _standByOpens = true;
    try {
      final ready = _ready;
      if (ready == null || !await ready.future || stale()) return;
      final wanted = await file();
      final player = _player;
      if (wanted == null || stale() || player is! PlayerNative || player.disposed) return;
      final sound = soundOpening(
        pictureFirst: SettingsService.instance.read(SettingsService.pictureBeforeSound),
        video: wanted.video,
      );
      // As the page does for this file.
      player
        ..preset(soundOpeningOption, sound)
        ..preset('content-color-transfer', wanted.video?.transfer ?? 'unknown');
      _lifecycle ??= AppLifecycleListener(onHide: () => unawaited(endStandBy()));
      final clock = Stopwatch()..start();
      final refusal = await player.standBy(
        Media(wanted.address.toString(), start: wanted.start, headers: wanted.headers),
        startAtKeyframe: wanted.start > Duration.zero,
        firstPictureAlone: firstPictureGoesAlone(sound),
        audioTrack: wanted.audioTrack,
        subtitleTrack: wanted.subtitleTrack,
      );
      // Taken with the file by then, or wanted no more.
      if (_isGone(player)) return;
      if (stale()) return await player.endStandBy();
      if (refusal != null) {
        _refusal = refusal;
        return;
      }
      _standByTimer = Timer(_standByLasts, () => unawaited(endStandBy()));
      while (await player.getProperty('start-standby-ready') != 'yes') {
        if (_isGone(player) || stale()) return;
        if (!player.isStandingBy || clock.elapsed > _standByPatience) return await _noStandBy(player, 'kein Bild');
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      final took = clock.elapsed;
      // Only there the decoder moves to the screen as it is.
      final output = await player.getProperty('current-vo');
      final decoder = await player.getProperty('hwdec-current');
      if (_isGone(player) || stale()) return;
      if (output != 'mediacodec' || decoder != 'mediacodec') {
        return await _noStandBy(player, 'Ausgabe $output, Decoder $decoder');
      }
      _standsSince = DateTime.now();
      _standsAfter = took;
      _refusal = null;
    } catch (e, stackTrace) {
      appLogger.w('No file stands by', error: e, stackTrace: stackTrace);
      if (!stale()) _refusal = 'Fehler';
    } finally {
      if (!stale()) _standByOpens = false;
    }
  }

  /// Whether a file is open, or being opened, to stand by.
  bool get isStandingBy {
    final player = _player;
    return _standByOpens || (player is PlayerNative && player.isStandingBy);
  }

  Future<void> _noStandBy(PlayerNative player, String reason) async {
    _standByTimer?.cancel();
    _refusal = reason;
    await player.endStandBy();
  }

  /// The file standing by is not wanted any more.
  Future<void> endStandBy() async {
    if (_videoComes) return;
    _standByWish++;
    _standByOpens = false;
    _standByTimer?.cancel();
    _standsFor = _refusal = null;
    _standsSince = null;
    _standsAfter = null;
    final player = _player;
    if (player is! PlayerNative) return;
    try {
      await player.endStandBy();
    } catch (e) {
      appLogger.d('File standing by not closed', error: e);
    }
  }

  /// A video is about to open and will [take] the spare: what stands by stays
  /// for it, while the pages behind it put their things away.
  void videoComes() {
    if (!onTv) return;
    _videoComes = true;
    _standByTimer?.cancel();
    _standByTimer = Timer(const Duration(seconds: 8), () {
      _videoComes = false;
      unawaited(endStandBy());
    });
  }

  /// Whether the file of a start stood by, for the start times.
  String standByNote({required bool used}) {
    final since = _standsSince;
    if (used) {
      if (since == null) return 'ja, aber ohne fertiges Bild';
      return 'ja, seit ${DateTime.now().difference(since).inSeconds} s, Bild nach ${_standsAfter?.inMilliseconds} ms';
    }
    if (_standsFor == null) return 'nein';
    return 'nein, ${_refusal ?? 'andere Datei oder Spur'}';
  }

  /// A start from standing by had its picture after [took], or none.
  void reportStandBy(Duration? took) => took != null && took <= _standByWorth ? _badStandBys = 0 : _badStandBys++;

  /// Hands the spare over, or null when there is none in working order. The
  /// caller owns it from then on.
  Future<Player?> take() async {
    final waiting = _timer;
    final player = _player;
    final ready = _ready;
    // Now: a rehearsal that finds its player gone ends without clearing it.
    final rehearsing = _rehearsing;
    _player = null;
    _ready = null;
    _ticker?.cancel();
    _standByTimer?.cancel();
    _standByWish++;
    _standByOpens = _videoComes = false;
    if (player == null) {
      waiting?.cancel();
      if (ready != null && !ready.isCompleted) ready.complete(false);
      return null;
    }
    // A spare that hangs must not hold the video up for good.
    final usable =
        ready != null &&
        (onTv || !_hasSlept) &&
        await ready.future.timeout(_patience, onTimeout: () => false) &&
        (!rehearsing || await _clear(player)) &&
        (!onTv || await _fitsTv(player)) &&
        !player.disposed;
    if (usable) {
      _handedOver = player;
      return player;
    }
    await _dispose(player);
    return null;
  }

  /// Starts in a row that failed on a spare of a TV.
  int _failures = 0;

  /// A video did not start on [player]. If that was a spare, there are no more
  /// of them. On a TV once is not enough: there a server that does not answer
  /// looks the same, and every spare is a player started anew.
  void reportFailure(Player player) {
    if (!identical(player, _handedOver)) return;
    // Reported from more than one place.
    _handedOver = null;
    if (onTv && ++_failures < 2) return;
    unawaited(close());
  }

  /// A video showed its picture on [player].
  void reportSuccess(Player player) {
    if (identical(player, _handedOver)) _failures = 0;
  }

  /// Ends this for good.
  Future<void> close() {
    _givenUp = true;
    _timer?.cancel();
    final ready = _ready;
    if (_player == null && ready != null && !ready.isCompleted) ready.complete(false);
    return _discard();
  }

  Future<void> _discard() async {
    final player = _player;
    _player = null;
    _ready = null;
    _ticker?.cancel();
    if (player != null) await _dispose(player);
  }

  Future<void> _dispose(Player player) async {
    try {
      await player.dispose().timeout(_patience);
    } catch (e) {
      appLogger.w('Spare player not disposed', error: e);
    }
  }

  /// Shows the picture at [start] of the file at [address] once, in the hidden
  /// window. [format] says what kind of picture it is; one of the same kind is
  /// not shown again. Ends early when the spare is taken.
  Future<void> rehearse({
    required Uri address,
    required Duration start,
    required String format,
    required ShaderPreset preset,
    required bool ambientLighting,
  }) async {
    if (!rehearses) return;
    final ready = _ready;
    if (ready == null || !await ready.future) return;
    final player = _player;
    final kind = '$format ${_size.width.round()}x${_size.height.round()} ${preset.id} $ambientLighting';
    if (player == null || _rehearsing || _rehearsed.contains(kind)) return;
    _rehearsing = true;
    try {
      await _fillWindow(player);
      if (_isGone(player)) return;
      final shaders = ShaderService(player);
      if (preset.isEnabled) await _doStep(shaders.applyPreset(preset));
      if (_isGone(player)) return;
      final shown = Future.any([
        player.streams.playbackRestart.first.then((_) => true),
        player.streams.fileLoadFailed.first.then((_) => false),
      ]).timeout(_rehearsalLimit, onTimeout: () => false).catchError((Object _) => false);
      await player.command([
        'loadfile',
        address.toString(),
        'replace',
        '-1',
        // Only for this file; the player is as before when it ends. Without a
        // cache it reads no further than it has to.
        [
          'aid=no',
          'sid=no',
          'secondary-sid=no',
          'cache=no',
          'hr-seek=no',
          if (start > Duration.zero) 'start=${start.inMilliseconds / 1000}',
        ].join(','),
      ]);
      if (!await shown || _isGone(player)) return;
      _rehearsed.add(kind);
      await Future<void>.delayed(_runOn);
      if (_isGone(player)) return;
      if (preset.isEnabled) await _doStep(shaders.reapplyForContent());
      if (ambientLighting) {
        final width = double.tryParse(await player.getProperty('dwidth') ?? '');
        final height = double.tryParse(await player.getProperty('dheight') ?? '');
        if (width != null && height != null && height > 0 && !_isGone(player)) {
          await _doStep(AmbientLightingService(player).enable(width / height));
        }
      }
      if (preset.isEnabled || ambientLighting) await Future<void>.delayed(_runOn);
    } catch (e, stackTrace) {
      appLogger.d('Rehearsal failed', error: e, stackTrace: stackTrace);
    } finally {
      final clean = _isGone(player) || await _clear(player);
      _rehearsing = false;
      if (!clean && !_isGone(player)) await _discard();
    }
  }

  Future<void> _doStep(Future<void> step) =>
      _step = step.then<void>((_) {}, onError: (Object e) => appLogger.d('Rehearsal without an effect', error: e));

  /// Ends a rehearsal and undoes its effects. False when the player does not
  /// come to rest.
  Future<bool> _clear(Player player) async {
    try {
      // Several commands of its own; the last ones must not follow these.
      await _step?.timeout(_patience);
      _step = null;
      await player.command(['stop']);
      await player.command(['change-list', 'glsl-shaders', 'clr', '']);
      await player.setProperty('keepaspect', 'yes');
      await player.setProperty('sub-video-rect-aspect', 'no');
      // Its last event has to be through, or it could be taken for one of the
      // next file. mpv calls itself idle a moment before that; twice in a row
      // with no file open is certain.
      var resting = 0;
      for (var i = 0; i < 80; i++) {
        final idle = await player.getProperty('idle-active') == 'yes' && !(player is PlayerBase && player.hasOpenFile);
        if (idle && ++resting == 2) return true;
        if (!idle) resting = 0;
        await Future<void>.delayed(const Duration(milliseconds: 4));
      }
    } catch (e) {
      appLogger.d('Spare player did not come to rest', error: e);
    }
    return false;
  }
}
