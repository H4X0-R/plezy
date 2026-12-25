import 'dart:async';

import 'package:flutter/foundation.dart';

import '../media/library_query.dart';
import '../media/media_item.dart';
import '../media/media_kind.dart';
import '../media/media_library.dart';
import '../media/media_server_client.dart';
import '../utils/app_logger.dart';
import '../utils/library_refresh_notifier.dart';

/// Nested collections ("sub-collections") built from collection labels.
///
/// A collection that carries the label `parent:<Title>` is treated as a
/// sub-collection of the collection titled `<Title>` in the same library
/// (matching is case-insensitive). Sub-collections are hidden from the
/// library's collections list and shown inside their parent collection.
///
/// The server keeps every collection as it is; this is purely a client-side
/// view, so it works with any backend that exposes labels/tags on collections.
class SubCollectionIndex {
  SubCollectionIndex._({required this.all, required Map<String, List<MediaItem>> children, required this.childIds})
    : _children = children;

  /// Label prefix marking a sub-collection, e.g. `parent:Marvel`.
  static const String labelPrefix = 'parent:';

  /// How long a built index is reused before it is fetched again.
  static const Duration _maxAge = Duration(minutes: 10);

  /// Parallel detail requests while reading labels the list rows omit.
  static const int _detailBatchSize = 8;

  static const int _listPageSize = 200;

  static final Map<String, _CacheEntry> _cache = {};
  static StreamSubscription<void>? _refreshSubscription;

  /// Every collection of the library, in server order.
  final List<MediaItem> all;

  /// Normalised parent title → its sub-collections.
  final Map<String, List<MediaItem>> _children;

  /// Ids of all collections that have a parent.
  final Set<String> childIds;

  /// Collections that are not a sub-collection of another one.
  List<MediaItem> get topLevel => [
    for (final c in all)
      if (!childIds.contains(c.id)) c,
  ];

  /// Sub-collections of [collection], in server order.
  List<MediaItem> childrenOf(MediaItem collection) =>
      _children[_normalize(collection.title ?? '')] ?? const <MediaItem>[];

  /// Type suffixes some server UIs append to a collection's name in dialogs
  /// (e.g. Plex: "Marvel (Sammlung) bearbeiten"); ignored when matching.
  static final RegExp _typeSuffix = RegExp(r'\s*\((sammlung|collection)\)\s*$', caseSensitive: false);

  static String _normalize(String value) => value.trim().toLowerCase().replaceFirst(_typeSuffix, '').trim();

  /// Parent titles named by [item]'s `parent:` labels.
  static List<String> parentTitlesOf(MediaItem item) {
    final result = <String>[];
    for (final raw in item.labels ?? const <String>[]) {
      final label = raw.trim();
      if (label.length <= labelPrefix.length) continue;
      if (!label.toLowerCase().startsWith(labelPrefix)) continue;
      final title = label.substring(labelPrefix.length).trim();
      if (title.isNotEmpty) result.add(title);
    }
    return result;
  }

  /// Collections titled like [collection] in the server's other movie and
  /// show libraries (case-insensitive, ignoring a "(Sammlung)" suffix), so a
  /// "Marvel" collection in Movies can also list the "Marvel" collection of
  /// TV Shows. At most one match per library.
  static Future<List<({MediaLibrary library, MediaItem collection})>> sameNamedInOtherLibraries(
    MediaServerClient client,
    MediaItem collection,
    String libraryId,
  ) async {
    final key = _normalize(collection.title ?? '');
    if (key.isEmpty) return const [];
    final libraries = await client.fetchLibraries();
    final result = <({MediaLibrary library, MediaItem collection})>[];
    for (final library in libraries) {
      if (library.id == libraryId || library.hidden) continue;
      if (library.kind != MediaKind.movie && library.kind != MediaKind.show) continue;
      try {
        var start = 0;
        MediaItem? match;
        while (match == null) {
          final page = await client.fetchCollectionsPage(library.id, start: start, size: _listPageSize);
          for (final c in page.items) {
            // Jellyfin lists collections server-wide; skip the one we are in.
            if (c.id != collection.id && _normalize(c.title ?? '') == key) {
              match = c;
              break;
            }
          }
          start += page.items.length;
          if (page.items.isEmpty || start >= page.totalCount) break;
        }
        if (match != null) result.add((library: library, collection: match));
      } catch (e) {
        appLogger.w('Same-named collections: could not read library ${library.title}', error: e);
      }
    }
    return result;
  }

  /// Forget every cached index (e.g. after collections changed).
  static void invalidate() {
    _cache.clear();
    _titleCountsAt = null;
  }

  // ---- Captions for collection cards ("12 Titel + 2 Untersammlungen + 2 Serien") ----

  /// Most recently built index per library id, read synchronously by cards.
  static final Map<String, SubCollectionIndex> _latestByLibrary = {};

  /// Normalised collection title → collections of that name in movie/show
  /// libraries, with their item counts.
  static Map<String, List<({String id, String libraryId, MediaKind kind, int count})>> _titleCounts = {};
  static DateTime? _titleCountsAt;
  static Future<void>? _titleCountsLoad;

  /// Reads the collection lists of all movie and show libraries so cards can
  /// name the contents of same-named collections. Cached for two minutes.
  static Future<void> preloadTitleCounts(MediaServerClient client) {
    final at = _titleCountsAt;
    if (at != null && DateTime.now().difference(at) < const Duration(minutes: 2)) return Future.value();
    return _titleCountsLoad ??= _loadTitleCounts(client).whenComplete(() => _titleCountsLoad = null);
  }

  static Future<void> _loadTitleCounts(MediaServerClient client) async {
    final counts = <String, List<({String id, String libraryId, MediaKind kind, int count})>>{};
    try {
      final libraries = await client.fetchLibraries();
      for (final library in libraries) {
        if (library.hidden) continue;
        if (library.kind != MediaKind.movie && library.kind != MediaKind.show) continue;
        var start = 0;
        while (true) {
          final page = await client.fetchCollectionsPage(library.id, start: start, size: _listPageSize);
          for (final c in page.items) {
            final count = c.childCount ?? c.leafCount ?? 0;
            counts
                .putIfAbsent(_normalize(c.title ?? ''), () => [])
                .add((id: c.id, libraryId: library.id, kind: library.kind, count: count));
          }
          start += page.items.length;
          if (page.items.isEmpty || start >= page.totalCount) break;
        }
      }
      // Sub-collection indexes of all these libraries, so captions can count
      // the sub-collections of same-named collections too.
      final libraryIds = {for (final list in counts.values) for (final e in list) e.libraryId};
      await Future.wait([
        for (final id in libraryIds)
          forLibrary(client, id).then<void>((_) {}, onError: (Object _) {}),
      ]);
      _titleCounts = counts;
      _titleCountsAt = DateTime.now();
      // In the background: needs the contents of parents and sub-collections,
      // and no listing should wait for that.
      unawaited(_loadHiddenCounts(client, counts));
    } catch (e) {
      appLogger.w('SubCollectionIndex: could not read collection counts', error: e);
    }
  }

  /// Collection id → how many of its items are hidden on its page because they
  /// sit in one of its sub-collections. Captions leave them out.
  static Map<String, int> _hiddenCounts = {};
  static int _hiddenCountsRun = 0;

  /// Parallel requests while reading collection contents for [_hiddenCounts].
  static const int _hiddenCountWorkers = 4;

  /// Bumped when captions change after cards were already built.
  static final ValueNotifier<int> captionRevision = ValueNotifier(0);

  static Future<void> _loadHiddenCounts(
    MediaServerClient client,
    Map<String, List<({String id, String libraryId, MediaKind kind, int count})>> counts,
  ) async {
    final run = ++_hiddenCountsRun;
    final itemIds = <String, Future<Set<String>>>{};
    Future<Set<String>> idsOf(String collectionId, String libraryId) => itemIds.putIfAbsent(collectionId, () async {
      final page = await client.fetchCollectionPage(collectionId, libraryId: libraryId);
      return {for (final item in page.items) item.id};
    });

    final jobs = <({String id, String libraryId, List<MediaItem> subs})>[
      for (final MapEntry(key: title, value: entries) in counts.entries)
        for (final entry in entries)
          if (_latestByLibrary[entry.libraryId]?._children[title] case final subs? when subs.isNotEmpty)
            (id: entry.id, libraryId: entry.libraryId, subs: subs),
    ];
    final result = <String, int>{};
    var next = 0;
    Future<void> worker() async {
      while (next < jobs.length && run == _hiddenCountsRun) {
        final job = jobs[next++];
        try {
          final own = await idsOf(job.id, job.libraryId);
          final members = <String>{};
          for (final sub in job.subs) {
            members.addAll(await idsOf(sub.id, job.libraryId));
          }
          result[job.id] = own.intersection(members).length;
        } catch (e) {
          appLogger.w('SubCollectionIndex: could not count hidden items of ${job.id}', error: e);
          final previous = _hiddenCounts[job.id];
          if (previous != null) result[job.id] = previous;
        }
      }
    }

    await Future.wait([for (var i = 0; i < _hiddenCountWorkers; i++) worker()]);
    // A newer run replaces this one.
    if (run != _hiddenCountsRun || mapEquals(result, _hiddenCounts)) return;
    _hiddenCounts = result;
    captionRevision.value++;
  }

  static int _visibleCount(String collectionId, int count) {
    final visible = count - (_hiddenCounts[collectionId] ?? 0);
    return visible < 0 ? 0 : visible;
  }

  /// Short caption for a collection card, from data already loaded
  /// (F = Filme, S = Serien, US = Untersammlungen). Same order as on the
  /// collection page: "22F + 2US + 2S" in a movie library, "2S + 22F + 2US" in
  /// a show library. Items hidden behind a sub-collection are not counted.
  /// Null when the collection's library kind is not known yet.
  static String? cardCaption(MediaItem collection) {
    final libraryId = collection.libraryId;
    final entries = _titleCounts[_normalize(collection.title ?? '')] ?? const [];
    final own = entries.where((e) => e.id == collection.id).firstOrNull;
    if (own == null) return null;

    var movies = 0;
    var shows = 0;
    void add(MediaKind kind, int count) {
      if (kind == MediaKind.show) {
        shows += count;
      } else {
        movies += count;
      }
    }

    add(own.kind, _visibleCount(own.id, collection.childCount ?? collection.leafCount ?? own.count));
    var subs = _latestByLibrary[libraryId ?? own.libraryId]?.childrenOf(collection).length ?? 0;
    for (final entry in entries) {
      if (entry.id == collection.id || entry.libraryId == own.libraryId) continue;
      add(entry.kind, _visibleCount(entry.id, entry.count));
      subs += _latestByLibrary[entry.libraryId]?.childrenOf(collection).length ?? 0;
    }

    final moviePart = movies > 0 ? '${movies}F' : null;
    final showPart = shows > 0 ? '${shows}S' : null;
    final subPart = subs > 0 ? '${subs}US' : null;
    final parts = own.kind == MediaKind.show ? [showPart, moviePart, subPart] : [moviePart, subPart, showPart];
    final caption = parts.nonNulls.join(' + ');
    return caption.isEmpty ? null : caption;
  }

  /// The index for [libraryId] on [client]. Reuses a cached index younger
  /// than [maxAge] (default ten minutes).
  static Future<SubCollectionIndex> forLibrary(MediaServerClient client, String libraryId, {Duration? maxAge}) {
    _refreshSubscription ??= LibraryRefreshNotifier().collectionsStream.listen((_) => invalidate());

    final key = '${identityHashCode(client)}:$libraryId';
    final cached = _cache[key];
    final limit = maxAge ?? _maxAge;
    if (cached != null && DateTime.now().difference(cached.createdAt) < limit) {
      return cached.future;
    }

    final future = _build(client, libraryId);
    _cache[key] = _CacheEntry(DateTime.now(), future);
    future.then<void>((index) {
      _latestByLibrary[libraryId] = index;
    }, onError: (Object _) {});
    // A failed build must not stay cached.
    future.catchError((Object _) {
      if (identical(_cache[key]?.future, future)) _cache.remove(key);
      return SubCollectionIndex._(all: const [], children: const {}, childIds: const {});
    });
    return future;
  }

  static Future<SubCollectionIndex> _build(MediaServerClient client, String libraryId) async {
    final all = <MediaItem>[];
    var start = 0;
    while (true) {
      final LibraryPage<MediaItem> page = await client.fetchCollectionsPage(
        libraryId,
        start: start,
        size: _listPageSize,
      );
      all.addAll(page.items);
      start += page.items.length;
      if (page.items.isEmpty || start >= page.totalCount) break;
    }

    // List rows may omit labels. If none of them carries any, read each
    // collection's details, which always include its labels.
    final listHasLabels = all.any((c) => c.labels != null);
    final collections = listHasLabels ? all : await _withDetails(client, all);

    final titles = {for (final c in collections) _normalize(c.title ?? '')};
    final children = <String, List<MediaItem>>{};
    final childIds = <String>{};
    for (final collection in collections) {
      for (final parent in parentTitlesOf(collection)) {
        final key = _normalize(parent);
        // Ignore labels pointing at a missing parent or at the collection itself,
        // so a typo never hides a collection for good.
        if (!titles.contains(key) || key == _normalize(collection.title ?? '')) continue;
        children.putIfAbsent(key, () => []).add(collection);
        childIds.add(collection.id);
      }
    }

    appLogger.d('SubCollectionIndex: ${collections.length} collections, ${childIds.length} sub-collections');
    return SubCollectionIndex._(all: collections, children: children, childIds: childIds);
  }

  static Future<List<MediaItem>> _withDetails(MediaServerClient client, List<MediaItem> items) async {
    final result = List<MediaItem>.of(items);
    for (var i = 0; i < items.length; i += _detailBatchSize) {
      final end = i + _detailBatchSize < items.length ? i + _detailBatchSize : items.length;
      final details = await Future.wait([
        for (var j = i; j < end; j++)
          client.fetchItem(items[j].id).catchError((Object e) {
            appLogger.w('SubCollectionIndex: could not load ${items[j].id}', error: e);
            return null;
          }),
      ]);
      for (var j = i; j < end; j++) {
        final detail = details[j - i];
        if (detail != null) result[j] = detail;
      }
    }
    return result;
  }
}

class _CacheEntry {
  _CacheEntry(this.createdAt, this.future);

  final DateTime createdAt;
  final Future<SubCollectionIndex> future;
}
