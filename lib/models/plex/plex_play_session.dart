import '../../services/start_times.dart';
import '../../utils/json_utils.dart';

/// Custom fork: something being played right now (from /status/sessions).
class PlexPlaySession {
  const PlexPlaySession({
    required this.key,
    required this.title,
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

  /// Season, number and name of an episode, the year of a film, the artist.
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
    final subtitle = switch (json['type']) {
      'episode' => [
        if (season != null && number != null) 'S$season E$number',
        if (name != null && name != title) name,
      ].join(' · '),
      'track' => parent,
      _ => text(json['year']),
    };
    final player = firstFlexibleMap(json['Player']);
    final transcode = firstFlexibleMap(json['TranscodeSession']);
    return PlexPlaySession(
      key: text(json['sessionKey']) ?? title,
      title: title,
      subtitle: text(subtitle),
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
}

enum PlexPlayMethod { directPlay, directStream, transcode }
