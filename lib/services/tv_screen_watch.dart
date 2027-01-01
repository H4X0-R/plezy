import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../utils/app_logger.dart';

/// Custom fork: whether there is a TV that is on at the other end of the HDMI
/// cable, and when the stick last slept. Only the TV build for Android tells;
/// everywhere else [tv] stays null and nothing depends on it.
class TvScreenWatch {
  static final TvScreenWatch instance = TvScreenWatch._();

  TvScreenWatch._();

  static const _channel = MethodChannel('plezy/tv_screen');

  /// Going to sleep and leaving the app come in either order.
  static const _sleepMargin = Duration(seconds: 5);

  /// A new picture format may take the output away this long.
  static const flicker = Duration(seconds: 3);

  static const _keptEvents = 12;

  final ValueNotifier<bool?> _tv = ValueNotifier(null);
  final List<String> _events = [];
  bool _started = false;
  bool _reports = false;
  DateTime? _sleptAt;
  DateTime? _goneAt;
  DateTime? _backAt;
  String? _sound;

  /// False once a TV that was there is gone, null where nothing is known.
  ValueListenable<bool?> get tv => _tv;

  /// Since when the TV is gone; null while it is there.
  DateTime? get goneSince => _tv.value == false ? _goneAt : null;

  /// Starts listening, once.
  void start() {
    if (_started) return;
    _started = true;
    _channel.setMethodCallHandler((call) async => _apply(call.arguments, event: call.method));
    unawaited(() async {
      try {
        _apply(await _channel.invokeMethod<Object?>('state'));
      } on MissingPluginException {
        // Not the TV build.
      } catch (e) {
        appLogger.d('TV output not watched', error: e);
      }
    }());
  }

  void _apply(Object? state, {String? event}) {
    if (state is! Map) return;
    _reports = true;
    final plugged = state['plugged'];
    final listed = state['listed'];
    final sleptAt = state['sleptAt'];
    if (sleptAt is int && sleptAt > 0) _sleptAt = DateTime.fromMillisecondsSinceEpoch(sleptAt);
    if (state['sound'] case final String sound) _sound = sound;
    final said = switch (event) {
      'plug' => plugged == true ? 'HDMI da' : 'HDMI weg',
      'devices' => listed == true ? 'Tonausgang da' : 'Tonausgang weg',
      'asleep' => 'Standby',
      'awake' => 'aufgewacht',
      'pictureRestarted' => 'Bildsignal neu gestartet',
      'pictureKept' => 'Bildsignal nicht neu gestartet',
      _ => null,
    };
    if (said != null) log(said);

    final bool? tv = plugged == false || listed == false ? false : (plugged == true || listed == true ? true : null);
    if (tv == _tv.value) return;
    if (tv == false) _goneAt = clock.now();
    if (tv == true && _goneAt != null) _backAt = clock.now();
    _tv.value = tv;
  }

  /// Whether nobody could watch at some time after [from]: the stick slept, or
  /// the TV was off for longer than a change of the picture format takes.
  bool wentDarkSince(DateTime from) {
    final sleptAt = _sleptAt;
    if (sleptAt != null && !sleptAt.isBefore(from.subtract(_sleepMargin))) return true;
    if (_tv.value == false) return true;
    final goneAt = _goneAt;
    final backAt = _backAt;
    return goneAt != null && backAt != null && !backAt.isBefore(from) && backAt.difference(goneAt) > flicker;
  }

  /// Keeps [event] with its time, for the next start times.
  void log(String event) {
    String two(int value) => value.toString().padLeft(2, '0');
    final now = clock.now();
    _events.add('${two(now.hour)}:${two(now.minute)}:${two(now.second)} $event');
    if (_events.length > _keptEvents) _events.removeAt(0);
    appLogger.d('TV output: $event');
  }

  /// For the start times: whether the TV shows, and what happened of late.
  /// Null where nothing tells.
  String? describe() {
    if (!_reports) return null;
    final now = switch (_tv.value) {
      true => 'erkannt',
      false => 'weg',
      null => 'keine Angabe vom Gerät',
    };
    final sound = _sound;
    return [sound == null ? now : '$now ($sound)', if (_events.isNotEmpty) 'zuletzt ${_events.join(', ')}'].join('; ');
  }

  @visibleForTesting
  void debugReset() {
    _tv.value = null;
    _events.clear();
    _started = _reports = false;
    _sleptAt = _goneAt = _backAt = null;
    _sound = null;
  }
}
