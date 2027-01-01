import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../media/catalog_item_ref.dart';
import '../media/media_item.dart';
import '../media/media_kind.dart';
import '../media/media_server_client.dart';
import '../utils/app_logger.dart';
import 'plex_client.dart';

/// Custom fork: a background for films and shows that have none.
///
/// Plex names a background only when one is chosen for the title. Often none
/// is, although it has several to choose from, and then only the cover was
/// left to show. So the best of those on offer is taken. It is kept on the
/// device; nothing is changed on the server.
class FoundBackgrounds {
  FoundBackgrounds._();

  @visibleForTesting
  FoundBackgrounds.forTesting({this.directory});

  static final FoundBackgrounds instance = FoundBackgrounds._();

  static const _fileName = 'backgrounds.json';
  static const _lasts = Duration(days: 7);

  /// Something without a background may get one soon.
  static const _noneLasts = Duration(days: 1);

  /// Where they are kept; the folder of the app unless given.
  Directory? directory;

  Map<String, _Found> _entries = {};
  final Map<String, Future<void>> _asking = {};
  Future<void>? _loading;
  bool _loaded = false;

  /// Whether [item] can be given a background here: it has none of its own and
  /// none of its show.
  static bool isMissing(MediaItem item) => !item.isCatalogItem && _idOf(item) != null && item.heroBackdropPaths.isEmpty;

  /// The title whose background is shown: the show for its episodes.
  static String? _idOf(MediaItem item) => switch (item.kind) {
    MediaKind.movie || MediaKind.show => item.id,
    MediaKind.season => item.parentId,
    MediaKind.episode => item.grandparentId,
    _ => null,
  };

  static String _keyOf(MediaItem item) => '${item.serverId}:${_idOf(item)}';

  /// The background found for [item], null when there is none or it has not
  /// been looked up.
  String? pathOf(MediaItem item) => isMissing(item) ? _entries[_keyOf(item)]?.path : null;

  /// Whether the answer of [pathOf] is final for now.
  bool isKnown(MediaItem item, MediaServerClient? client) =>
      !isMissing(item) || client is! PlexClient || (_loaded && _entries.containsKey(_keyOf(item)));

  /// Looks up a background for [item] unless a recent one is known.
  Future<void> find(MediaItem item, MediaServerClient? client) async {
    if (!isMissing(item) || client is! PlexClient) return;
    await _load();
    final key = _keyOf(item);
    final entry = _entries[key];
    if (entry != null && !entry.isOld) return;
    await (_asking[key] ??= _ask(key, _idOf(item)!, client).whenComplete(() {
      // Not returned: it would wait for itself.
      _asking.remove(key);
    }));
  }

  Future<void> _ask(String key, String id, PlexClient client) async {
    try {
      _entries[key] = _Found(await client.fetchBestBackground(id), _Found.now());
      await _save();
    } catch (e) {
      appLogger.d('No background looked up', error: e);
    }
  }

  Future<File> _file() async => File(p.join((directory ?? await getApplicationSupportDirectory()).path, _fileName));

  Future<void> _load() => _loading ??= () async {
    try {
      final file = await _file();
      if (await file.exists()) {
        final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        _entries = {for (final MapEntry(:key, :value) in json.entries) key: ?_Found.fromJson(value), ..._entries};
      }
    } catch (e) {
      appLogger.d('Kept backgrounds not read', error: e);
    }
    _loaded = true;
  }();

  Future<void> _saving = Future.value();

  /// One after the other, never half a file when the app is closed meanwhile.
  Future<void> _save() => _saving = _saving.then((_) async {
    try {
      final file = await _file();
      final fresh = File('${file.path}.neu');
      await fresh.writeAsString(jsonEncode(_entries));
      await fresh.rename(file.path);
    } catch (e) {
      appLogger.d('Backgrounds not kept', error: e);
    }
  });
}

class _Found {
  const _Found(this.path, this.at);

  /// Null when the server has none to offer.
  final String? path;

  /// When it was looked up, in seconds.
  final int at;

  static int now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  bool get isOld {
    final age = now() - at;
    return age < 0 || age > (path == null ? FoundBackgrounds._noneLasts : FoundBackgrounds._lasts).inSeconds;
  }

  static _Found? fromJson(Object? json) => switch (json) {
    [final String path, final int at] => _Found(path.isEmpty ? null : path, at),
    _ => null,
  };

  List<Object> toJson() => [path ?? '', at];
}
