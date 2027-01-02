import '../../i18n/strings.g.dart';
import '../../services/start_times.dart';
import '../../utils/json_utils.dart';
import '../../utils/language_codes.dart';

/// Custom fork: something being played right now (from /status/sessions).
class PlexPlaySession {
  const PlexPlaySession({
    required this.key,
    required this.title,
    this.episode,
    this.subtitle,
    this.thumb,
    this.user,
    this.player,
    required this.paused,
    required this.method,
    required this.position,
    required this.duration,
    this.startKey,
    this.remote = false,
  });

  final String key;

  /// The show, film or song.
  final String title;

  /// "S2E1"
  final String? episode;

  /// The language heard, then that of the subtitles if they are on ("Deutsch ·
  /// Englisch"), or the artist.
  final String? subtitle;
  final String? thumb;
  final String? user;
  final String? player;
  final bool paused;
  final PlexPlayMethod method;
  final Duration position;

  /// Zero when Plex does not know it, as for live TV.
  final Duration duration;

  /// For [StartTimes.of].
  final String? startKey;

  /// Watched from outside the home network.
  final bool remote;

  double get progress =>
      duration > Duration.zero ? (position.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0) : 0;

  /// Null for a row that names nothing.
  static PlexPlaySession? fromJson(Map<String, dynamic> json) {
    String? text(Object? value) => firstNonBlank([value?.toString()]);
    final name = text(json['title']);
    final parent = text(json['grandparentTitle']);
    final title = json['type'] == 'episode' ? parent ?? name : name ?? parent;
    if (title == null) return null;
    final season = flexibleInt(json['parentIndex']);
    final number = flexibleInt(json['index']);
    final languages = _languages(json);
    final player = firstFlexibleMap(json['Player']);
    final transcode = firstFlexibleMap(json['TranscodeSession']);
    return PlexPlaySession(
      key: text(json['sessionKey']) ?? title,
      title: title,
      episode: json['type'] == 'episode' && season != null && number != null ? 'S${season}E$number' : null,
      subtitle: json['type'] == 'track' ? parent : languages,
      thumb: firstNonBlank([
        if (json['type'] == 'episode') json['grandparentThumb']?.toString(),
        json['thumb']?.toString(),
        json['parentThumb']?.toString(),
      ]),
      user: text(firstFlexibleMap(json['User'])?['title']),
      player: firstNonBlank([player?['title']?.toString(), player?['product']?.toString()]),
      paused: player?['state'] == 'paused',
      method: transcode == null
          ? PlexPlayMethod.directPlay
          : transcode['videoDecision'] == 'transcode'
          ? PlexPlayMethod.transcode
          : PlexPlayMethod.directStream,
      position: Duration(milliseconds: flexibleIntOrZero(json['viewOffset'])),
      duration: Duration(milliseconds: flexibleIntOrZero(json['duration'])),
      startKey: StartTimes.keyFor(text(player?['machineIdentifier']), text(json['ratingKey'])),
      remote: switch (firstFlexibleMap(json['Session'])?['location']) {
        final String location when location.isNotEmpty => location != 'lan',
        _ => player?['local'] != null && !flexibleBool(player!['local']),
      },
    );
  }

  static String? _languages(Map<String, dynamic> json) {
    // Without a mark there is nothing to choose from.
    Map<String, dynamic>? chosen(Object? list) {
      final all = flexibleMapList(list);
      return all.where((e) => flexibleBool(e['selected'])).firstOrNull ?? all.firstOrNull;
    }

    final streams = flexibleMapList(chosen(chosen(json['Media'])?['Part'])?['Stream']);
    Map<String, dynamic>? selected(int type) =>
        streams.where((s) => flexibleInt(s['streamType']) == type && flexibleBool(s['selected'])).firstOrNull;
    final sounds = streams.where((s) => flexibleInt(s['streamType']) == 2);
    final audio = selected(2) ?? (sounds.length == 1 ? sounds.single : null);
    final subtitles = selected(3);
    if (audio == null && subtitles == null) return null;
    return [_language(audio), if (subtitles != null) _language(subtitles)].join(' · ');
  }

  static String _language(Map<String, dynamic>? stream) {
    final code = firstNonBlank([stream?['languageCode']?.toString(), stream?['languageTag']?.toString()]);
    return firstNonBlank([
          if (code != null) LanguageCodes.getLanguageName(code.split('-').first),
          stream?['language']?.toString(),
        ]) ??
        t.common.unknown;
  }
}

enum PlexPlayMethod { directPlay, directStream, transcode }
