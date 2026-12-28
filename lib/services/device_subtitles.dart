import 'dart:async';

import '../media/media_source_info.dart';
import '../mpv/mpv.dart';
import '../utils/language_codes.dart';
import '../utils/subtitle_forced_semantics.dart';
import 'settings_service.dart';
import 'subtitle_preference.dart';

/// Custom fork: whether this device shows subtitles, and in which language,
/// for every film and episode until that is changed here. Plex only.
///
/// A subtitle for the foreign parts only never comes on by itself and is not
/// remembered; it is there for the video it was picked in.
abstract final class DeviceSubtitles {
  /// Null while nothing was picked on this device, empty for off, otherwise
  /// the language in ISO 639-1.
  static String? get choice => SettingsService.instanceOrNull?.read(SettingsService.subtitlesOnDevice);

  /// The viewer picked [track], or off.
  static void remember(SubtitleTrack track) {
    final settings = SettingsService.instanceOrNull;
    if (settings == null) return;
    final off = track.id == SubtitleTrack.off.id;
    if (!off && track.effectiveForced) return;
    final value = off ? '' : _code(track.language);
    if (value == null || value == choice) return;
    unawaited(settings.write(SettingsService.subtitlesOnDevice, value));
  }

  /// The row that comes on by itself. Without a choice on this device it is
  /// the server's.
  static MediaSubtitleTrack? rowFor(List<MediaSubtitleTrack> rows) => _pick(
    rows,
    forced: (row) => row.effectiveForced,
    language: (row) => row.languageCode ?? row.language,
    preselected: (row) => row.selected,
    external: (row) => row.isExternal,
  );

  /// [rowFor] among the tracks of the player, for a video of which the server
  /// told nothing.
  static SubtitleTrack? nativeFor(List<SubtitleTrack> tracks) => _pick(
    [
      for (final track in tracks)
        if (track.id != SubtitleTrack.auto.id && track.id != SubtitleTrack.off.id) track,
    ],
    forced: (track) => track.effectiveForced,
    language: (track) => track.language,
    preselected: (track) => track.isDefault,
    external: (track) => track.isExternal && !track.isContainer,
  );

  /// What of [preference] goes along to another video. Null leaves it to
  /// [rowFor], so that a video without the language does not turn subtitles off
  /// for all that follow.
  static SubtitlePreference? carried(SubtitlePreference? preference) {
    final intent = SubtitlePreference.demoteToIntent(preference);
    final wanted = choice;
    if (intent is SubtitleIntentPreference) {
      if (intent.intent.forced) return null;
      return wanted == null || wanted == _code(intent.intent.language) ? intent : null;
    }
    return wanted == null ? intent : null;
  }

  static String? _code(String? language) => language == null ? null : LanguageCodes.getIso6391Code(language);

  static T? _pick<T extends Object>(
    List<T> tracks, {
    required bool Function(T track) forced,
    required String? Function(T track) language,
    required bool Function(T track) preselected,
    required bool Function(T track) external,
  }) {
    final wanted = choice;
    if (wanted == null) {
      final track = tracks.where(preselected).firstOrNull;
      return track == null || forced(track) ? null : track;
    }
    if (wanted.isEmpty) return null;
    // On stays on: in the other language where there is none in this one.
    for (final code in {wanted, 'de', 'en'}) {
      final full = [
        for (final track in tracks)
          if (!forced(track) && _code(language(track)) == code) track,
      ];
      if (full.isEmpty) continue;
      return full.where(preselected).firstOrNull ?? full.where((track) => !external(track)).firstOrNull ?? full.last;
    }
    return null;
  }
}
