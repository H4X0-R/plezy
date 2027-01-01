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
import '../utils/cover_score.dart';
import 'content_changes.dart';
import 'plex_client.dart';
import 'sub_collections.dart';

/// What stands on a cover: one score, or the lowest and the highest of a
/// collection. In tenths, as they are shown.
@immutable
class CoverScore {
  const CoverScore(this.low, this.high);

  CoverScore.of(double score) : this((score * 10).round(), (score * 10).round());

  final int low;
  final int high;

  String get label => low == high ? _text(low) : '${_text(low)}–${_text(high)}';

  static String _text(int tenths) => (tenths / 10).toStringAsFixed(1);

  @override
  bool operator ==(Object other) => other is CoverScore && other.low == low && other.high == high;

  @override
  int get hashCode => Object.hash(low, high);
}

/// Custom fork: the scores on the covers of films, shows, seasons, episodes and
/// collections, and of whatever is presented at the top of the home page.
///
/// Lists name only one or two ratings of a film, all of them come with the
/// film itself. So the films on screen are asked for together, in the
/// background and after everything else, and the scores are kept on the device.
/// From then on they are there at once and only looked up again now and then.
class CoverScores {
  CoverScores._() {
    ContentChanges.instance.addListener(() => _contentChanged = _now());
  }

  @visibleForTesting
  CoverScores.forTesting({this.directory});

  static final CoverScores instance = CoverScores._();

  static const _fileName = 'cover_scores.json';
  static const _filmsAtOnce = 40;
  static const _maxEntries = 8000;
  static const _lasts = Duration(days: 7);

  /// Something without a rating may get one soon.
  static const _noneLasts = Duration(days: 1);
  static const _tryAgain = Duration(minutes: 10);

  /// Scrolling asks for many covers; they are fetched once it slows down.
  static const _rest = Duration(milliseconds: 250);

  /// The first page comes first after the start of the app.
  static const _firstRest = Duration(milliseconds: 1500);

  /// So long a starting video has the line for itself.
  static const _videoFirst = Duration(seconds: 20);

  /// Where the scores are kept; the folder of the app unless given.
  Directory? directory;

  /// Goes up when scores became known.
  final ValueNotifier<int> revision = ValueNotifier(0);

  Map<String, _Entry> _entries = {};
  final Map<String, _Wish> _wishes = {};
  final Set<String> _asking = {};
  final Map<String, DateTime> _failed = {};
  Future<void>? _loading;
  bool _loaded = false;
  Timer? _timer;
  bool _running = false;
  bool _ranOnce = false;
  DateTime? _holdUntil;
  int _contentChanged = 0;

  static int _now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  /// Made of what is in it, as Plex has no ratings for it.
  static bool _isGroup(MediaItem item) => item.kind == MediaKind.collection || item.kind == MediaKind.season;

  static bool _hasScore(MediaItem item) =>
      !item.isCatalogItem &&
      switch (item.kind) {
        MediaKind.movie || MediaKind.show || MediaKind.season || MediaKind.episode || MediaKind.collection => true,
        _ => false,
      };

  /// The score of [item] as far as it is known, and has it looked up with
  /// [client] when it is not, or is old. Null while it is being looked up.
  /// [cover] is what shows it, until [gone].
  CoverScore? scoreOf(MediaItem item, MediaServerClient? client, {Object? cover}) {
    if (!_hasScore(item)) return null;
    final isTitle = item.kind != MediaKind.collection;
    // Other servers name every rating in their lists.
    if (isTitle && client != null && client is! PlexClient) return _fromList(item);

    final key = item.globalKey;
    final entry = _entries[key];
    final failedAt = _failed[key];
    final failed = failedAt != null && DateTime.now().difference(failedAt) < _tryAgain;
    if (client != null && !failed && !_asking.contains(key) && (!_loaded || _isOld(entry, item))) {
      // Asked for last, fetched first: that is what is on screen.
      final covers = _wishes.remove(key)?.covers ?? {};
      _wishes[key] = _Wish(item, client, covers..add(cover ?? this));
      _schedule();
    } else if (!_loaded) {
      unawaited(_load());
    }
    if (entry != null) return entry.score;
    return isTitle && (client == null || failed) ? _fromList(item) : null;
  }

  /// [cover] does not show [item] any more, so its score is not looked up
  /// unless another one does.
  void gone(MediaItem item, Object cover) {
    final key = item.globalKey;
    final covers = _wishes[key]?.covers;
    if (covers == null || !covers.remove(cover) || covers.isNotEmpty) return;
    _wishes.remove(key);
    if (_wishes.isEmpty) _timer?.cancel();
  }

  /// What stands on the cover of [item], which is no collection, null when that is not known.
  double? knownScoreOf(MediaItem item) => switch (_entries[item.globalKey]?.score) {
    final score? => score.low / 10,
    null => null,
  };

  bool _isOld(_Entry? entry, MediaItem item) {
    if (entry == null) return true;
    final age = _now() - entry.at;
    if (age < 0 || age > (entry.score == null ? _noneLasts : _lasts).inSeconds) return true;
    return _isGroup(item) && (entry.count != _countOf(item) || entry.at < _contentChanged);
  }

  static int _countOf(MediaItem item) => item.childCount ?? item.leafCount ?? 0;

  static CoverScore? _fromList(MediaItem item) {
    final score = coverScoreOf(item.ratings ?? const []);
    return score == null ? null : CoverScore.of(score);
  }

  /// A video starts and needs the line for itself.
  void videoStarts() => _holdUntil = DateTime.now().add(_videoFirst);

  void _schedule() {
    if (_running) return;
    _timer?.cancel();
    _timer = Timer(_ranOnce ? _rest : _firstRest, () => unawaited(run()));
  }

  /// Looks up everything that is asked for.
  @visibleForTesting
  Future<void> run() async {
    if (_running) return;
    _timer?.cancel();
    _running = _ranOnce = true;
    var found = false;
    try {
      await _load();
      while (_wishes.isNotEmpty) {
        final wait = _holdUntil?.difference(DateTime.now());
        if (wait != null && !wait.isNegative) await Future<void>.delayed(wait);
        _wishes.removeWhere((key, wish) => !_isOld(_entries[key], wish.item));
        final next = _next();
        if (next.isEmpty) break;
        final keys = {for (final wish in next) wish.item.globalKey};
        _wishes.removeWhere((key, _) => keys.contains(key));
        _asking.addAll(keys);
        try {
          if (next.first.item.kind == MediaKind.collection) {
            await _askCollection(next.first);
          } else if (next.first.item.kind == MediaKind.season) {
            await _askSeason(next.first);
          } else {
            await _askFilms(next.first.client as PlexClient, [for (final wish in next) wish.item]);
          }
          found = true;
        } catch (e) {
          appLogger.d('Cover scores not loaded', error: e);
          final now = DateTime.now();
          for (final key in keys) {
            _failed[key] = now;
          }
        } finally {
          _asking.removeAll(keys);
        }
        revision.value++;
      }
    } finally {
      _running = false;
    }
    if (found) await _save();
  }

  /// The films and episodes on screen in one go, then seasons and collections
  /// one by one.
  List<_Wish> _next() {
    final wishes = _wishes.values.toList().reversed;
    final film = wishes.where((wish) => !_isGroup(wish.item)).firstOrNull;
    if (film == null) return wishes.take(1).toList();
    return wishes
        .where((wish) => !_isGroup(wish.item) && identical(wish.client, film.client))
        .take(_filmsAtOnce)
        .toList();
  }

  Future<void> _askFilms(PlexClient client, List<MediaItem> items) async {
    final ratings = await client.fetchRatings([for (final item in items) item.id]);
    for (final item in items) {
      final score = coverScoreOf(ratings[item.id] ?? item.ratings ?? const []);
      _remember(item, score == null ? null : CoverScore.of(score));
    }
  }

  /// From the lowest to the highest score of everything in the collection and
  /// in those nested in it.
  Future<void> _askCollection(_Wish wish) async {
    final client = wish.client;
    final libraryId = wish.item.libraryId;
    final index = libraryId == null ? null : await SubCollectionIndex.forLibrary(client, libraryId);
    final titles = <String, MediaItem>{};
    final seen = <String>{};
    final open = [wish.item];
    while (open.isNotEmpty) {
      final collection = open.removeLast();
      if (!seen.add(collection.id)) continue;
      final page = await client.fetchCollectionPage(collection.id, libraryId: libraryId);
      for (final item in page.items) {
        if (item.kind == MediaKind.movie || item.kind == MediaKind.show) titles[item.globalKey] = item;
      }
      open.addAll(index?.childrenOf(collection) ?? const []);
    }

    final scores = await _scoresOf(client, titles.values);
    if (scores.isEmpty) return _remember(wish.item, null);
    var low = scores.first.low;
    var high = scores.first.high;
    for (final score in scores) {
      if (score.low < low) low = score.low;
      if (score.high > high) high = score.high;
    }
    _remember(wish.item, CoverScore(low, high));
  }

  /// The average of the episodes in it.
  Future<void> _askSeason(_Wish wish) async {
    final children = await wish.client.fetchChildren(wish.item.id);
    final scores = await _scoresOf(wish.client, children.where((item) => item.kind == MediaKind.episode));
    if (scores.isEmpty) return _remember(wish.item, null);
    final sum = scores.fold(0, (sum, score) => sum + score.low);
    _remember(wish.item, CoverScore.of(sum / scores.length / 10));
  }

  /// The scores of those [items] that have one, looked up where not known.
  Future<List<CoverScore>> _scoresOf(MediaServerClient client, Iterable<MediaItem> items) async {
    if (client is! PlexClient) return [for (final item in items) ?_fromList(item)];
    final unknown = [
      for (final item in items)
        if (_isOld(_entries[item.globalKey], item)) item,
    ];
    for (var i = 0; i < unknown.length; i += _filmsAtOnce) {
      await _askFilms(client, unknown.skip(i).take(_filmsAtOnce).toList());
    }
    return [for (final item in items) ?_entries[item.globalKey]?.score];
  }

  void _remember(MediaItem item, CoverScore? score) {
    final count = _isGroup(item) ? _countOf(item) : 0;
    _failed.remove(item.globalKey);
    _entries[item.globalKey] = _Entry(score, _now(), count);
  }

  Future<File> _file() async => File(p.join((directory ?? await getApplicationSupportDirectory()).path, _fileName));

  Future<void> _load() => _loading ??= () async {
    try {
      final file = await _file();
      if (await file.exists()) {
        final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        _entries = {for (final MapEntry(:key, :value) in json.entries) key: ?_Entry.fromJson(value), ..._entries};
      }
    } catch (e) {
      appLogger.d('Kept cover scores not read', error: e);
    }
    _loaded = true;
    revision.value++;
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
      appLogger.d('Cover scores not kept', error: e);
    }
  }
}

class _Wish {
  const _Wish(this.item, this.client, this.covers);

  final MediaItem item;
  final MediaServerClient client;
  final Set<Object> covers;
}

class _Entry {
  const _Entry(this.score, this.at, this.count);

  /// Null when there is no rating.
  final CoverScore? score;

  /// When it was looked up, in seconds.
  final int at;

  /// How much was in the collection then.
  final int count;

  static _Entry? fromJson(Object? json) => switch (json) {
    [final int low, final int high, final int at, final int count] => _Entry(
      low == 0 ? null : CoverScore(low, high),
      at,
      count,
    ),
    _ => null,
  };

  List<int> toJson() => [score?.low ?? 0, score?.high ?? 0, at, count];
}
