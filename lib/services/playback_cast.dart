import 'dart:math' as math;

import '../media/media_item.dart';
import '../media/media_kind.dart';
import '../media/media_role.dart';
import '../media/media_server_client.dart';
import '../utils/app_logger.dart';
import 'plex_client.dart';

/// Custom fork: who is in [item], for the row below the timeline.
///
/// Lists the app plays from carry no cast or only its first names, so the item
/// is asked for in full. The people of an episode come first, then those of the
/// show who are in the same season.
Future<List<MediaRole>> loadPlaybackCast(MediaItem item, MediaServerClient client) async {
  if (item.kind != MediaKind.episode) return _orElse(await _rolesOf(client, item.id), item.roles);
  final showId = item.grandparentId;
  final [own, show, ...episodes] = await Future.wait([
    _rolesOf(client, item.id),
    showId == null ? Future.value(const <MediaRole>[]) : _rolesOf(client, showId),
  ]).then((roles) async => [...roles, if (roles.last.isNotEmpty) ...await _castsOfSeason(client, item)]);
  return mergeCast(_orElse(own, item.roles), showCastInSeason(show, episodes));
}

/// So many episodes around the one playing speak for the season.
const _episodesAsked = 30;

/// Who is in each episode of [item]'s season; empty when that is not known.
Future<List<List<MediaRole>>> _castsOfSeason(MediaServerClient client, MediaItem item) async {
  final seasonId = item.parentId;
  if (seasonId == null || client is! PlexClient) return const [];
  try {
    final episodes = await client.fetchChildren(seasonId);
    final at = episodes.indexWhere((episode) => episode.id == item.id);
    final first = (at - _episodesAsked ~/ 2).clamp(0, math.max(0, episodes.length - _episodesAsked)).toInt();
    final ids = [for (final episode in episodes.skip(first).take(_episodesAsked)) episode.id];
    return ids.isEmpty ? const [] : await client.fetchCasts(ids);
  } catch (e) {
    appLogger.d('Cast of the season not loaded', error: e);
    return const [];
  }
}

/// Those of [show] who are in one of the season's [episodes].
///
/// The cast of a show is that of all its seasons. Some episodes name their
/// guests alone, though, and then nothing tells who else is in the season: all
/// of [show] stay. Regulars are named when at least two of the show's people
/// are in half of the episodes or more.
List<MediaRole> showCastInSeason(List<MediaRole> show, List<List<MediaRole>> episodes) {
  final count = <String, int>{};
  for (final cast in episodes) {
    for (final name in {for (final person in cast) _nameOf(person)}) {
      count[name] = (count[name] ?? 0) + 1;
    }
  }
  final regulars = show.where((person) => (count[_nameOf(person)] ?? 0) * 2 >= math.max(1, episodes.length));
  if (episodes.isEmpty || regulars.length < 2) return show;
  return [
    for (final person in show)
      if (count.containsKey(_nameOf(person))) person,
  ];
}

String _nameOf(MediaRole person) => person.tag.trim().toLowerCase();

Future<List<MediaRole>> _rolesOf(MediaServerClient client, String id) async {
  try {
    return (await client.fetchItem(id))?.roles ?? const [];
  } catch (e) {
    appLogger.d('Cast not loaded', error: e);
    return const [];
  }
}

/// [first], then who only [second] has. Someone in both keeps the place and
/// the part from [first]; what is missing there comes from [second].
List<MediaRole> mergeCast(List<MediaRole> first, List<MediaRole> second) {
  final byName = <String, MediaRole>{};
  for (final role in [...first, ...second]) {
    final name = _nameOf(role);
    if (name.isEmpty) continue;
    final known = byName[name];
    byName[name] = known == null
        ? role
        : MediaRole(
            id: known.id ?? role.id,
            tag: known.tag,
            role: _textOr(known.role, role.role),
            thumbPath: _textOr(known.thumbPath, role.thumbPath),
          );
  }
  return byName.values.toList();
}

String? _textOr(String? value, String? other) => value == null || value.trim().isEmpty ? other : value;

List<MediaRole> _orElse(List<MediaRole> value, List<MediaRole>? other) => value.isEmpty ? other ?? const [] : value;
