import '../media/media_item.dart';
import '../media/media_kind.dart';
import '../media/media_role.dart';
import '../media/media_server_client.dart';
import '../utils/app_logger.dart';

/// Custom fork: who is in [item], for the row below the timeline.
///
/// Lists the app plays from carry no cast or only its first names, so the item
/// is asked for in full. An episode often names its guests alone; the cast of
/// the show follows them.
Future<List<MediaRole>> loadPlaybackCast(MediaItem item, MediaServerClient client) async {
  final showId = item.kind == MediaKind.episode ? item.grandparentId : null;
  final [own, show] = await Future.wait([
    _rolesOf(client, item.id),
    showId == null ? Future.value(const <MediaRole>[]) : _rolesOf(client, showId),
  ]);
  return mergeCast(own.isEmpty ? item.roles ?? const [] : own, show);
}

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
    final name = role.tag.trim();
    if (name.isEmpty) continue;
    final known = byName[name.toLowerCase()];
    byName[name.toLowerCase()] = known == null
        ? role
        : MediaRole(
            id: known.id ?? role.id,
            tag: known.tag,
            role: _orElse(known.role, role.role),
            thumbPath: _orElse(known.thumbPath, role.thumbPath),
          );
  }
  return byName.values.toList();
}

String? _orElse(String? value, String? other) => value == null || value.trim().isEmpty ? other : value;
