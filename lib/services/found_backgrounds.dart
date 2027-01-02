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
import '../metadata_edit/metadata_edit_models.dart';
import '../utils/app_logger.dart';
import '../utils/external_ids.dart';
import 'custom_updater.dart';
import 'plex_client.dart';

/// Reads the list of backgrounds from the home server. Throws when it is not
/// there.
typedef BackgroundListReader = Future<Object?> Function();

/// Custom fork: better backgrounds for films and shows.
///
/// Plex chooses one by itself, often a poor one, and for some titles none at
/// all. So the one Radarr or Sonarr puts first is shown instead; the home
/// server lists them. What was chosen by hand stays, Plex marks it as locked.
/// Without the list, a title without a background gets the best Plex has.
///
/// The choice is kept on the device and only looked into again when Plex names
/// another background, or now and then. Nothing is changed on the server.
class FoundBackgrounds {
  FoundBackgrounds._() : _readList = customBuildNumber > 0 ? _fromHomeServer : null;

  @visibleForTesting
  FoundBackgrounds.forTesting({this.directory, this._readList});

  static final FoundBackgrounds instance = FoundBackgrounds._();

  static const _fileName = 'backgrounds.json';
  static const _atOnce = 40;
  static const _maxEntries = 8000;
  static const _maxPrepared = 120;
  static const _lasts = Duration(days: 30);

  /// What the list does not name yet may be there soon.
  static const _unlistedLasts = Duration(hours: 1);

  /// Something without a background may get one soon.
  static const _noneLasts = Duration(days: 1);
  static const _listLasts = Duration(minutes: 10);
  static const _tryAgain = Duration(minutes: 10);

  /// Covers on screen are looked up after everything else.
  static const _rest = Duration(milliseconds: 600);

  /// So long a starting video has the line for itself.
  static const _videoFirst = Duration(seconds: 20);

  /// Where they are kept; the folder of the app unless given.
  Directory? directory;

  /// Null where there is no home server.
  final BackgroundListReader? _readList;

  /// Counts up whenever [pathOf] may answer differently.
  final ValueNotifier<int> revision = ValueNotifier(0);

  Map<String, _Found> _entries = {};
  final Map<String, _Wish> _wishes = {};
  final Map<String, Future<void>> _asking = {};
  Future<void>? _loading;
  bool _loaded = false;
  Timer? _timer;
  bool _running = false;
  DateTime? _holdUntil;

  Map<String, Map<String, dynamic>>? _list;
  DateTime? _listAt;
  DateTime? _listFailedAt;

  bool get _listGone {
    final at = _listFailedAt;
    return at != null && DateTime.now().difference(at) < _tryAgain;
  }

  bool get _mayReplace => _readList != null && !_listGone;

  /// The title whose background is shown: the show for its episodes.
  static String? _idOf(MediaItem item) => switch (item.kind) {
    _ when item.isCatalogItem => null,
    MediaKind.movie || MediaKind.show => item.id,
    MediaKind.season => item.parentId,
    MediaKind.episode => item.grandparentId,
    _ => null,
  };

  static String _keyOf(MediaItem item) => '${item.serverId}:${_idOf(item)}';

  /// What Plex shows, empty when it has none.
  static String _artOf(MediaItem item) => item.heroBackdropPaths.firstOrNull ?? '';

  /// Whether another background is to be looked up for [item].
  bool _isWanted(MediaItem item, MediaServerClient? client) =>
      client is PlexClient && _idOf(item) != null && (_artOf(item).isEmpty || _mayReplace);

  /// The background to show for [item] instead of its own, null when its own
  /// stays or nothing is known.
  String? pathOf(MediaItem item) => _idOf(item) == null ? null : _entries[_keyOf(item)]?.path;

  /// Whether the answer of [pathOf] is final for now.
  bool isKnown(MediaItem item, MediaServerClient? client) =>
      !_isWanted(item, client) || (_loaded && _entries.containsKey(_keyOf(item)));

  /// [item] with the background to show. Its own comes second, should the
  /// other one not load.
  MediaItem shown(MediaItem item) {
    final path = pathOf(item);
    if (path == null) return item;
    final own = [
      for (final art in item.heroBackdropPaths)
        if (art != path) art,
    ];
    // For episodes the background of the show comes first, otherwise last.
    return item.kind == MediaKind.episode
        ? item.copyWith(
            artPath: own.firstOrNull ?? '',
            backdropPaths: own,
            grandparentArtPath: path,
            grandparentBackdropPaths: [path],
            backgroundSquarePath: '',
          )
        : item.copyWith(
            artPath: path,
            backdropPaths: [path],
            grandparentArtPath: own.firstOrNull ?? '',
            grandparentBackdropPaths: own,
            backgroundSquarePath: '',
          );
  }

  /// The background to show for the film or show [item] on its own page for
  /// pictures; not for a season, which has one of its own there.
  String? choiceFor(MediaItem item) =>
      item.kind == MediaKind.movie || item.kind == MediaKind.show ? pathOf(item) : null;

  /// The backgrounds Plex offers, with the one shown instead of its own marked
  /// as chosen. It goes on top when Plex does not have it.
  List<MetadataArtworkOption> marked(List<MetadataArtworkOption> options, MediaItem item) {
    final path = choiceFor(item);
    if (path == null) return options;
    // Plex hands the same picture out under addresses of its own.
    final name = Uri.tryParse(path)?.pathSegments.lastOrNull ?? '';
    bool isIt(MetadataArtworkOption option) =>
        option.sourceUrl == path ||
        option.thumbnailPath == path ||
        (path.startsWith('http') &&
            name.length > 4 &&
            (option.sourceUrl.contains(name) || option.thumbnailPath.contains(name)));
    final at = options.indexWhere(isIt);
    return [
      if (at < 0) MetadataArtworkOption(id: path, thumbnailPath: path, sourceUrl: path, selected: true),
      for (final (index, option) in options.indexed) option.copyWith(selected: index == at),
    ];
  }

  /// Reads what is kept, so that it is there for the first picture.
  Future<void> load() => _load();

  /// Looks up a background for [item] unless a recent one is known.
  Future<void> find(MediaItem item, MediaServerClient? client) async {
    if (!_isWanted(item, client)) return;
    await _load();
    if (!_isOld(item)) return;
    final key = _keyOf(item);
    final asking = _asking[key];
    if (asking != null) return asking;
    final wish = _Wish(item, client as PlexClient, urgent: true);
    _wishes[key] = wish;
    final done = _asking[key] = wish.done.future;
    unawaited(_run());
    await done;
  }

  /// Has the background of a title on screen looked up before it is opened.
  void prepare(MediaItem item, MediaServerClient? client) {
    if (!_mayReplace || !_isWanted(item, client)) return;
    final key = _keyOf(item);
    if (_asking.containsKey(key) || (_loaded && !_isOld(item))) return;
    _wishes.remove(key);
    _wishes[key] = _Wish(item, client as PlexClient, urgent: false);
    final waiting = [
      for (final MapEntry(:key, :value) in _wishes.entries)
        if (!value.urgent) key,
    ];
    waiting.take(waiting.length - _maxPrepared.clamp(0, waiting.length)).forEach(_wishes.remove);
    if (_running) return;
    _timer?.cancel();
    _timer = Timer(_rest, () => unawaited(_run()));
  }

  /// [item] is not on screen any more.
  void gone(MediaItem item) {
    final key = _keyOf(item);
    if (_wishes[key]?.urgent ?? true) return;
    _wishes.remove(key);
    if (_wishes.isEmpty) _timer?.cancel();
  }

  /// A video starts and needs the line for itself.
  void videoStarts() => _holdUntil = DateTime.now().add(_videoFirst);

  bool _isOld(MediaItem item) {
    final entry = _entries[_keyOf(item)];
    if (entry == null || entry.art != _artOf(item)) return true;
    final age = _now() - entry.at;
    return age < 0 || age > entry.lasts.inSeconds;
  }

  static int _now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  Future<void> _run() async {
    if (_running) return;
    _timer?.cancel();
    _running = true;
    try {
      await _load();
      while (_wishes.isNotEmpty) {
        if (!_wishes.values.any((wish) => wish.urgent)) {
          final wait = _holdUntil?.difference(DateTime.now());
          if (wait != null && !wait.isNegative) {
            _timer = Timer(wait, () => unawaited(_run()));
            return;
          }
          _wishes.removeWhere((key, wish) => !_isOld(wish.item));
          if (_wishes.isEmpty) return;
        }
        final next = _next();
        final before = {for (final key in next.keys) key: _entries[key]?.path};
        try {
          await _ask(next);
          if (before.entries.any((e) => _entries[e.key]?.path != e.value)) revision.value++;
          await _save();
        } catch (e) {
          appLogger.d('No backgrounds looked up', error: e);
        } finally {
          for (final MapEntry(:key, :value) in next.entries) {
            if (!value.urgent) continue;
            unawaited(_asking.remove(key));
            value.done.complete();
          }
        }
      }
    } finally {
      _running = false;
    }
  }

  /// What is waited for, and with it what is on screen, from one server.
  Map<String, _Wish> _next() {
    final waiting = _wishes.entries.toList().reversed.toList();
    final client = (waiting.where((e) => e.value.urgent).firstOrNull ?? waiting.first).value.client;
    final mine = waiting.where((e) => identical(e.value.client, client));
    final next = Map.fromEntries(
      [...mine.where((e) => e.value.urgent), ...mine.where((e) => !e.value.urgent)].take(_atOnce),
    );
    next.keys.forEach(_wishes.remove);
    return next;
  }

  Future<void> _ask(Map<String, _Wish> wishes) async {
    final client = wishes.values.first.client;
    final list = await _currentList();
    final facts = list == null
        ? const <String, ({ExternalIds ids, bool chosen})>{}
        : await client.fetchBackgroundFacts([for (final wish in wishes.values) _idOf(wish.item)!]);
    for (final MapEntry(:key, :value) in wishes.entries) {
      final item = value.item;
      final art = _artOf(item);
      final fact = facts[_idOf(item)];
      if (art.isNotEmpty && fact == null) continue;
      if (art.isNotEmpty && fact!.chosen) {
        _entries[key] = _Found(null, _now(), art, _Why.settled);
        continue;
      }
      final listed = fact == null ? null : _inList(list!, item.kind == MediaKind.movie ? 'filme' : 'serien', fact.ids);
      if (listed != null) {
        _entries[key] = _Found(listed, _now(), art, _Why.settled);
      } else if (art.isNotEmpty) {
        _entries[key] = _Found(null, _now(), art, _Why.unlisted);
      } else {
        try {
          final best = await client.fetchBestBackground(_idOf(item)!);
          _entries[key] = _Found(best, _now(), art, best == null ? _Why.none : _Why.unlisted);
        } catch (e) {
          appLogger.d('No background looked up', error: e);
        }
      }
    }
  }

  static String? _inList(Map<String, Map<String, dynamic>> list, String kind, ExternalIds ids) {
    final pictures = list[kind] ?? const {};
    for (final key in ['tmdb:${ids.tmdb}', 'tvdb:${ids.tvdb}', 'imdb:${ids.imdb}']) {
      if (pictures[key] case final String url when url.startsWith('http')) return url;
    }
    return null;
  }

  /// The list of the home server, null when it cannot be reached.
  Future<Map<String, Map<String, dynamic>>?> _currentList() async {
    final at = _listAt;
    if (at != null && DateTime.now().difference(at) < _listLasts) return _list;
    if (!_mayReplace) return _list;
    try {
      final json = await _readList!();
      if (json is! Map) throw const FormatException('Not a list of backgrounds');
      _list = {
        for (final MapEntry(:key, :value) in json.entries)
          if (value is Map<String, dynamic>) '$key': value,
      };
      _listAt = DateTime.now();
    } catch (e) {
      appLogger.d('List of backgrounds not reached: $e');
      _listFailedAt = DateTime.now();
    }
    return _list;
  }

  static Future<Object?> _fromHomeServer() async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final request = await client.getUrl(Uri.parse('$customUpdateBase/hintergruende.json'));
      final response = await request.close().timeout(const Duration(seconds: 5));
      if (response.statusCode != 200) throw HttpException('${response.statusCode}');
      return jsonDecode(await response.transform(utf8.decoder).join().timeout(const Duration(seconds: 10)));
    } finally {
      client.close(force: true);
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
    if (_entries.isNotEmpty) revision.value++;
  }();

  Future<void> _save() async {
    try {
      if (_entries.length > _maxEntries) {
        final newest = _entries.entries.toList()..sort((a, b) => b.value.at.compareTo(a.value.at));
        _entries = Map.fromEntries(newest.take(_maxEntries));
      }
      final file = await _file();
      // Never half a file when the app is closed meanwhile.
      final fresh = File('${file.path}.neu');
      await fresh.writeAsString(jsonEncode(_entries));
      await fresh.rename(file.path);
    } catch (e) {
      appLogger.d('Backgrounds not kept', error: e);
    }
  }
}

class _Wish {
  _Wish(this.item, this.client, {required this.urgent});

  final MediaItem item;
  final PlexClient client;

  /// Whether someone waits for it.
  final bool urgent;
  final Completer<void> done = Completer();
}

/// How sure a choice is, and so how long it lasts.
enum _Why {
  /// Chosen by hand, or named by the list.
  settled(FoundBackgrounds._lasts),
  unlisted(FoundBackgrounds._unlistedLasts),
  none(FoundBackgrounds._noneLasts);

  const _Why(this.lasts);

  final Duration lasts;
}

class _Found {
  const _Found(this.path, this.at, this.art, this.why);

  /// Null when what Plex shows stays.
  final String? path;

  /// When it was looked up, in seconds.
  final int at;

  /// What Plex showed then.
  final String art;
  final _Why why;

  Duration get lasts => why.lasts;

  static _Found? fromJson(Object? json) => switch (json) {
    [final String path, final int at, final String art, final int why] when why >= 0 && why < _Why.values.length =>
      _Found(path.isEmpty ? null : path, at, art, _Why.values[why]),
    _ => null,
  };

  List<Object> toJson() => [path ?? '', at, art, why.index];
}
