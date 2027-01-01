import 'dart:async';

import '../mpv/mpv.dart';
import '../utils/subtitle_forced_semantics.dart';
import 'playback_start_trace.dart';
import 'start_report_upload.dart';

/// Custom fork: whether a subtitle from the file shows anything after the
/// viewer picked it, sent to where the start times go. A TV has no other way
/// to tell a track without text from one that is not drawn.
///
/// No addresses, tokens or titles, as for the start times.
class SubtitleShownReport {
  SubtitleShownReport._();

  static const _every = Duration(seconds: 2);
  static const _looks = 30;

  static Timer? _timer;

  /// The viewer picked [track] in [player].
  static void picked(Player player, SubtitleTrack track) {
    _timer?.cancel();
    _timer = null;
    if (!PlaybackStartTrace.wantsPlayerLog || track.isExternal) return;
    if (track.id == SubtitleTrack.off.id || track.id == SubtitleTrack.auto.id) return;
    watch(player, track, send: StartReportUpload.send);
  }

  /// Looks at [player] for a minute, or until another track plays, and hands
  /// what it saw to [send].
  static void watch(Player player, SubtitleTrack track, {required void Function(String text) send}) {
    final starts = <String>{};
    final seen = <String>[];
    var looks = 0;
    var busy = false;
    _timer = Timer.periodic(_every, (timer) async {
      if (busy) return;
      busy = true;
      final playing = await _ask(player, 'sid');
      final start = await _ask(player, 'sub-start');
      if (start != null && starts.add(start)) seen.add('${looks * 2 + 2} s: ab $start');
      busy = false;
      if (!timer.isActive) return;
      final gone = playing != track.id;
      if (++looks < _looks && !gone) return;
      timer.cancel();
      final tracks = player.state.tracks.subtitle;
      send(
        [
          'Untertitel aus der Datei gewählt: ${_facts(track)}',
          'Alle: ${tracks.map(_facts).join('; ')}',
          'Beobachtet: ${looks * 2} s${gone ? ', dann spielte ${playing ?? 'nichts'}' : ''}',
          'Sichtbar geschaltet: ${await _ask(player, 'sub-visibility') ?? '?'}, '
              'Ausgabe ${await _ask(player, 'current-vo') ?? '?'}, '
              'Versatz ${await _ask(player, 'sub-delay') ?? '?'}, '
              'Stelle ${await _ask(player, 'time-pos') ?? '?'}',
          seen.isEmpty ? 'Kein Untertitel kam' : '${seen.length} kamen: ${seen.join(', ')}',
        ].join('\n'),
      );
    });
  }

  static String _facts(SubtitleTrack track) => [
    track.id,
    track.language ?? '?',
    track.codec ?? '?',
    if (track.isDefault) 'Standard',
    if (track.effectiveForced) 'erzwungen',
    if (track.isExternal) 'extern',
  ].join(' ');

  /// Null where the player has no answer, as between two subtitles.
  static Future<String?> _ask(Player player, String name) async {
    try {
      final value = await player.getProperty(name);
      return value == null || value.isEmpty ? null : value;
    } catch (_) {
      return null;
    }
  }
}
