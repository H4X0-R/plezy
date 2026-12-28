import 'dart:async';

import 'package:clock/clock.dart';

import '../../services/tv_screen_watch.dart';

/// Custom fork: has the player pause once the TV is gone, instead of playing
/// on for nobody.
///
/// The output also goes away for a moment while the TV changes to another
/// picture format, so a TV counts as off after [TvScreenWatch.flicker]. One
/// that is back within [soon] of the pause goes on playing by itself; later,
/// only the viewer does that.
class TvGoneGuard {
  TvGoneGuard({required this._watch, required this._wantsToPlay, required this._pause, required this._back});

  static const soon = Duration(seconds: 10);
  static const _again = Duration(milliseconds: 500);
  static const _givesUp = Duration(minutes: 1);
  static const _calmChecks = 3;

  final TvScreenWatch _watch;

  /// Whether the player plays or is about to.
  final bool Function() _wantsToPlay;

  /// Pauses the player. False while a video is still being opened, which could
  /// start it after the pause. Called until it was true a few times running.
  final bool Function() _pause;

  /// The TV is back after the player was paused; `resume` when it goes on.
  final void Function({required bool resume}) _back;

  Timer? _timer;
  DateTime? _pausedAt;
  bool _wasPlaying = false;
  int _calm = 0;

  /// Whether the player stands still for lack of a TV.
  bool get holds => _pausedAt != null;

  void attach() {
    _watch.tv.addListener(_onTv);
    // The TV may have been turned off while the video was being opened.
    final goneSince = _watch.goneSince;
    if (goneSince == null) return;
    final gone = clock.now().difference(goneSince);
    if (gone < soon) _arm(TvScreenWatch.flicker - gone);
  }

  void _onTv() {
    if (_watch.tv.value == false) {
      _arm(TvScreenWatch.flicker);
      return;
    }
    _timer?.cancel();
    _timer = null;
    final pausedAt = _pausedAt;
    if (pausedAt == null) return;
    _pausedAt = null;
    final resume = _wasPlaying && clock.now().difference(pausedAt) <= soon;
    if (_wasPlaying) _watch.log(resume ? 'läuft weiter' : 'bleibt pausiert');
    _back(resume: resume);
  }

  void _arm(Duration patience) {
    _timer?.cancel();
    _timer = Timer(patience.isNegative ? Duration.zero : patience, _onGone);
  }

  void _onGone() {
    _timer = null;
    if (_pausedAt == null) {
      _pausedAt = clock.now();
      _calm = 0;
      _wasPlaying = _wantsToPlay();
      if (_wasPlaying) _watch.log('pausiert');
    }
    _calm = _pause() ? _calm + 1 : 0;
    final waited = clock.now().difference(_pausedAt!);
    if (_calm < _calmChecks && waited < _givesUp) _timer = Timer(_again, _onGone);
  }

  /// The player plays. After the pause has settled that is the viewer's wish,
  /// whatever the output says.
  void played() {
    if (_timer == null) _pausedAt = null;
  }

  void dispose() {
    _watch.tv.removeListener(_onTv);
    _timer?.cancel();
    _timer = null;
  }
}
