import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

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
import 'custom_updater.dart';
import 'plex_client.dart';
import 'start_report_upload.dart';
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
///
/// The devices share them over the home server: what one looked up, all others
/// read at their start. Once a day one of them goes through all libraries, so
/// that new titles have theirs before anybody sees them.
class CoverScores {
  CoverScores._() : _shared = customBuildNumber > 0 ? const SharedCoverScores() : null {
    ContentChanges.instance.addListener(() => _contentChanged = _now());
  }

  @visibleForTesting
  CoverScores.forTesting({this.directory, this._shared});

  static final CoverScores instance = CoverScores._();

  static const _fileName = 'cover_scores.json';
  static const _filmsAtOnce = 40;
  static const _maxEntries = 20000;
  static const _lasts = Duration(days: 7);

  /// Something without a rating may get one soon. Every daily round asks again.
  static const _noneLasts = Duration(hours: 18);
  static const _tryAgain = Duration(minutes: 1);

  /// Scrolling asks for many covers; they are fetched once it slows down.
  static const _rest = Duration(milliseconds: 250);

  /// The first page comes first after the start of the app.
  static const _firstRest = Duration(milliseconds: 1500);

  /// So long a starting video has the line for itself.
  static const _videoFirst = Duration(seconds: 20);

  /// How often the shared ones are read while the app is open.
  static const _sharedLasts = Duration(minutes: 30);

  /// Nothing on screen waits longer than that for the home server.
  static const _sharedPatience = Duration(milliseconds: 1200);

  /// How old the last round through all libraries may be. A TV has better
  /// things to do and leaves it to the others for a while.
  static const _roundEvery = Duration(hours: 20);
  static const _roundOnTvEvery = Duration(days: 3);

  /// So long after the first cover the round starts.
  static const _roundRest = Duration(seconds: 20);
  static const _roundPage = 500;
  static const _roundPause = Duration(milliseconds: 100);

  /// Null where there is no home server.
  final SharedCoverScores? _shared;

  /// Whether the device pays for its data; then there is no round.
  bool onMobileData = false;

  /// Looked up here and not with the home server yet.
  final Set<String> _unsent = {};
  Future<void>? _readingShared;
  DateTime? _sharedAt;

  /// When all libraries were last gone through, in seconds; null while the
  /// home server is out of reach.
  int? _roundAt;
  Timer? _roundTimer;
  DateTime? _roundTriedAt;
  final Map<String, PlexClient> _clients = {};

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
  Timer? _retry;
  bool _running = false;
  bool _ranOnce = false;
  DateTime? _holdUntil;
  int _contentChanged = 0;

  /// Reads what is known, here and at the home server, so that the scores are
  /// there together with the first covers.
  Future<void> load() async {
    await _load();
    await _readShared();
  }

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
    if (client is PlexClient) _planRound(client);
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
    unawaited(_load());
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
      await _readShared().timeout(_sharedPatience, onTimeout: () {});
      while (_wishes.isNotEmpty) {
        await _videoStarted();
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
            await _askSeasons(next);
          } else {
            await _askFilms(next.first.client as PlexClient, [for (final wish in next) wish.item]);
          }
          found = true;
        } catch (e) {
          appLogger.d('Cover scores not loaded', error: e);
          final now = DateTime.now();
          for (final wish in next) {
            if (_isOld(_entries[wish.item.globalKey], wish.item)) _failed[wish.item.globalKey] = now;
          }
          // What is still on screen asks again by itself.
          _retry ??= Timer(_tryAgain, () {
            _retry = null;
            revision.value++;
          });
        } finally {
          _asking.removeAll(keys);
        }
        revision.value++;
      }
    } finally {
      _running = false;
    }
    if (found) {
      await _save();
      unawaited(_send());
    }
  }

  Future<void> _videoStarted() async {
    final wait = _holdUntil?.difference(DateTime.now());
    if (wait != null && !wait.isNegative) await Future<void>.delayed(wait);
  }

  /// Takes over what others looked up later than this device.
  Future<void> _readShared() {
    final shared = _shared;
    final at = _sharedAt;
    if (shared == null || (at != null && DateTime.now().difference(at) < _sharedLasts)) return Future.value();
    return _readingShared ??= () async {
      try {
        final all = await shared.read();
        await _load();
        var news = 0;
        for (final MapEntry(:key, :value) in all.scores.entries) {
          final entry = _Entry.fromJson(value);
          final mine = _entries[key];
          if (entry == null || (mine != null && mine.at >= entry.at)) continue;
          _entries[key] = entry;
          news++;
        }
        // What is known here and not there yet is of use to the others.
        for (final MapEntry(:key, :value) in _entries.entries) {
          final theirs = _Entry.fromJson(all.scores[key]);
          if (theirs == null || theirs.at < value.at) _unsent.add(key);
        }
        _roundAt = all.roundAt;
        unawaited(_send());
        if (news > 0) {
          revision.value++;
          await _save();
        }
      } catch (e) {
        _roundAt = null;
        appLogger.d('Shared cover scores not read: $e');
      } finally {
        _sharedAt = DateTime.now();
        _readingShared = null;
      }
    }();
  }

  Future<void> _send({int? roundAt}) async {
    final shared = _shared;
    if (shared == null || _roundAt == null || (_unsent.isEmpty && roundAt == null)) return;
    final keys = _unsent.toList();
    _unsent.clear();
    try {
      await shared.send({for (final key in keys) key: ?_entries[key]?.toJson()}, roundAt: roundAt);
      if (roundAt != null) _roundAt = roundAt;
    } catch (e) {
      _unsent.addAll(keys);
      appLogger.d('Cover scores not shared: $e');
    }
  }

  void _planRound(PlexClient client) {
    if (_shared == null) return;
    _clients['${client.serverId}'] = client;
    final tried = _roundTriedAt;
    if (_roundTimer != null || (tried != null && DateTime.now().difference(tried) < _sharedLasts)) return;
    _roundTimer = Timer(_roundRest, () async {
      try {
        await goRound();
      } catch (e) {
        appLogger.d('Cover scores: not all libraries gone through', error: e);
      } finally {
        _roundTriedAt = DateTime.now();
        _roundTimer = null;
      }
    });
  }

  /// Looks up whatever in the libraries has no score yet or an old one, unless
  /// a device did that lately.
  @visibleForTesting
  Future<void> goRound() async {
    await load();
    final last = _roundAt;
    if (last == null || onMobileData) return;
    final every = customFlavor == 'tv' ? _roundOnTvEvery : _roundEvery;
    final begin = _now();
    if (begin - last < every.inSeconds) return;

    for (final client in _clients.values.toList()) {
      await _goThrough(client);
    }
    await _send(roundAt: begin);
  }

  Future<void> _goThrough(PlexClient client) async {
    for (final library in await client.fetchLibraries()) {
      if (library.kind != MediaKind.movie && library.kind != MediaKind.show) continue;
      if (library.kind == MediaKind.movie) {
        await _lookUp(client, await _all(client, library.id, type: 1));
      } else {
        await _lookUp(client, await _all(client, library.id, type: 2));
        final episodes = await _all(client, library.id, type: 4);
        await _lookUp(client, episodes);
        final bySeason = <String, List<MediaItem>>{};
        for (final episode in episodes) {
          if (episode.parentId case final season?) (bySeason[season] ??= []).add(episode);
        }
        for (final season in await _all(client, library.id, type: 3)) {
          // Also when an episode got its rating only after the last look.
          final score = _averageOf(_known(bySeason[season.id] ?? const []));
          final entry = _entries[season.globalKey];
          if (_isOld(entry, season) || entry!.score?.low != score?.low) _remember(season, score);
        }
      }
      // All of them: their own number of titles does not tell that one nested in
      // them got a new film, nor that a film got its rating.
      for (final collection in (await SubCollectionIndex.forLibrary(client, library.id)).all) {
        await _videoStarted();
        await _askCollection(_Wish(collection, client, {}));
        await Future<void>.delayed(_roundPause);
      }
      revision.value++;
      await _save();
      await _send();
    }
  }

  /// Everything of a [type] in a library, with little more than its number.
  Future<List<MediaItem>> _all(PlexClient client, String libraryId, {required int type}) async {
    final all = <MediaItem>[];
    while (true) {
      await _videoStarted();
      final page = await client.fetchLibraryPage(
        libraryId,
        start: all.length,
        size: _roundPage,
        filters: {
          'type': '$type',
          'excludeElements':
              'Media,Image,Role,Director,Writer,Producer,Genre,Country,Guid,Collection,Label,Field,UltraBlurColors',
          'excludeFields': 'summary,tagline',
        },
      );
      all.addAll(page.items);
      if (page.items.isEmpty || all.length >= page.totalSize) return all;
      await Future<void>.delayed(_roundPause);
    }
  }

  Future<void> _lookUp(PlexClient client, List<MediaItem> items) async {
    final unknown = [
      for (final item in items)
        if (_isOld(_entries[item.globalKey], item)) item,
    ];
    for (var i = 0; i < unknown.length; i += _filmsAtOnce) {
      await _videoStarted();
      await _askFilms(client, unknown.skip(i).take(_filmsAtOnce).toList());
      await Future<void>.delayed(_roundPause);
    }
  }

  /// The films and episodes on screen in one go, then the seasons of a show and
  /// the collections one by one.
  List<_Wish> _next() {
    final wishes = _wishes.values.toList().reversed;
    final film = wishes.where((wish) => !_isGroup(wish.item)).firstOrNull;
    if (film == null) {
      final first = wishes.firstOrNull;
      if (first == null) return const [];
      final show = first.item.parentId;
      if (first.item.kind != MediaKind.season || show == null) return [first];
      // All seasons of the show, in their order.
      return _wishes.values
          .where(
            (wish) =>
                wish.item.kind == MediaKind.season &&
                wish.item.parentId == show &&
                identical(wish.client, first.client),
          )
          .toList();
    }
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

  /// The average of the episodes in each. Every season shows its score as soon
  /// as it is there.
  Future<void> _askSeasons(List<_Wish> wishes) async {
    final client = wishes.first.client;
    final show = wishes.first.item.parentId;
    final all = wishes.length > 1 && show != null && client is PlexClient
        ? await client.fetchEpisodesInShort(show)
        : null;
    for (final wish in wishes) {
      await _videoStarted();
      final episodes = all == null || all.isEmpty
          ? (await client.fetchChildren(wish.item.id)).where((item) => item.kind == MediaKind.episode)
          : all.where((episode) => episode.parentId == wish.item.id);
      _remember(wish.item, _averageOf(await _scoresOf(client, episodes)));
      revision.value++;
    }
  }

  static CoverScore? _averageOf(List<CoverScore> scores) {
    if (scores.isEmpty) return null;
    return CoverScore.of(scores.fold(0, (sum, score) => sum + score.low) / scores.length / 10);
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
    return _known(items);
  }

  List<CoverScore> _known(Iterable<MediaItem> items) => [for (final item in items) ?_entries[item.globalKey]?.score];

  void _remember(MediaItem item, CoverScore? score) {
    final count = _isGroup(item) ? _countOf(item) : 0;
    _failed.remove(item.globalKey);
    _entries[item.globalKey] = _Entry(score, _now(), count);
    _unsent.add(item.globalKey);
  }

  Future<File> _file() async => File(p.join((directory ?? await getApplicationSupportDirectory()).path, _fileName));

  Future<void> _load() => _loading ??= () async {
    try {
      final file = await _file();
      if (await file.exists()) {
        final text = await file.readAsString();
        // A long list would hold up the pictures.
        final json = text.length < 50000 ? jsonDecode(text) as Map<String, dynamic> : await _decode(text);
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

Future<Map<String, dynamic>> _decode(String text) =>
    Isolate.run(() => jsonDecode(text) as Map<String, dynamic>, debugName: 'cover scores');

/// Custom fork: the scores all devices share, kept by the container in
/// `custom/server`. Numbers of Plex and scores, no titles.
class SharedCoverScores {
  const SharedCoverScores();

  static const _patience = Duration(seconds: 2);

  /// Throws when the home server is out of reach or does not keep scores yet.
  Future<({Map<String, dynamic> scores, int roundAt})> read() async {
    final client = HttpClient()..connectionTimeout = _patience;
    try {
      final request = await client.getUrl(Uri.parse('${StartReportUpload.address}/noten'));
      final response = await request.close().timeout(_patience);
      if (response.statusCode != 200) throw HttpException('${response.statusCode}');
      final text = await response.transform(utf8.decoder).join().timeout(const Duration(seconds: 10));
      final json = await _decode(text);
      return (scores: json['noten'] as Map<String, dynamic>, roundAt: json['runde'] as int);
    } finally {
      client.close(force: true);
    }
  }

  /// [roundAt] says that all libraries were gone through then.
  Future<void> send(Map<String, List<int>> scores, {int? roundAt}) async {
    final client = HttpClient()..connectionTimeout = _patience;
    try {
      final body = utf8.encode(jsonEncode({'noten': scores, 'runde': ?roundAt}));
      final request = await client.postUrl(Uri.parse('${StartReportUpload.address}/noten'));
      request
        ..contentLength = body.length
        ..add(body);
      final response = await request.close().timeout(const Duration(seconds: 10));
      await response.drain<void>();
      if (response.statusCode >= 300) throw HttpException('${response.statusCode}');
    } finally {
      client.close(force: true);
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
