import 'dart:async';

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
    } catch (e) {
      appLogger.w('SubCollectionIndex: could not read collection counts', error: e);
    }
  }

  /// Short caption for a collection card, e.g. "22F + 2US + 2S"
  /// (F = Filme, S = Serien, US = Untersammlungen), from data already loaded.
  /// Null when the collection's library kind is not known yet.
  static String? cardCaption(MediaItem collection) {
    final libraryId = collection.libraryId;
    final entries = _titleCounts[_normalize(collection.title ?? '')] ?? const [];
    final own = entries.where((e) => e.id == collection.id).firstOrNull;
    if (own == null) return null;

    String letter(MediaKind kind) => kind == MediaKind.show ? 'S' : 'F';
    final parts = <String>[];
    final count = collection.childCount ?? collection.leafCount ?? own.count;
    if (count > 0) parts.add('$count${letter(own.kind)}');

    var subs = libraryId == null ? 0 : (_latestByLibrary[libraryId]?.childrenOf(collection).length ?? 0);
    for (final entry in entries) {
      if (entry.id == collection.id || entry.libraryId == own.libraryId) continue;
      subs += _latestByLibrary[entry.libraryId]?.childrenOf(collection).length ?? 0;
    }
    if (subs > 0) parts.add('${subs}US');

    for (final entry in entries) {
      if (entry.id == collection.id || entry.libraryId == own.libraryId || entry.count <= 0) continue;
      parts.add('${entry.count}${letter(entry.kind)}');
    }
    return parts.isEmpty ? null : parts.join(' + ');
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
