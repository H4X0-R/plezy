import '../media/library_query.dart';
import '../media/media_item.dart';
import '../media/media_server_client.dart';
import '../utils/media_server_http_client.dart';
import 'recent_tags_service.dart';

/// Custom fork: the order of the collections in "Add to collection": the ones
/// last added to from this device, then the ones last changed on the server.
///
/// Which were used is kept next to the recently used labels, per profile,
/// server and library.
class RecentCollections {
  const RecentCollections({required this.profileId, required this.serverId, required this.libraryId});

  final String? profileId;
  final String? serverId;
  final String libraryId;

  static const _pageSize = 100;
  static const _atOnce = 4;

  String get _field => 'collections:$libraryId';

  bool get _canKeep => (profileId?.isNotEmpty ?? false) && serverId != null;

  List<String> get _ids => _canKeep
      ? RecentTagsService.getRecentTags(profileId: profileId!, serverId: serverId!, fieldId: _field)
      : const [];

  /// Something was added to the collection [id].
  Future<void> used(String id) async {
    if (!_canKeep) return;
    await RecentTagsService.addRecentTags([id], profileId: profileId!, serverId: serverId!, fieldId: _field);
  }

  /// All collections of the library in that order. They have to be there
  /// before they can be sorted, so the pages after the first come together.
  Future<LibraryPage<MediaItem>> load(MediaServerClient client, {AbortController? abort}) async {
    Future<LibraryPage<MediaItem>> page(int start) =>
        client.fetchCollectionsPage(libraryId, start: start, size: _pageSize, abort: abort);

    final first = await page(0);
    final items = [...first.items];
    // A server may hand out smaller pages than asked for.
    final step = items.length;
    var total = step == 0 ? 0 : first.totalCount;
    while (items.length < total) {
      final starts = [for (var start = items.length; start < total; start += step) start].take(_atOnce);
      final pages = await Future.wait(starts.map(page));
      if (pages.first.items.isEmpty) break;
      for (final page in pages) {
        items.addAll(page.items);
      }
      // Without an exact total every page only says whether there is more.
      total = pages.last.totalCount;
    }
    final sorted = sort({for (final item in items) item.id: item}.values.toList());
    return LibraryPage(items: sorted, totalCount: sorted.length, offset: 0);
  }

  List<MediaItem> sort(List<MediaItem> collections) {
    final ids = _ids;
    int rank(MediaItem item) => switch (ids.indexOf(item.id)) {
      -1 => ids.length,
      final index => index,
    };
    final ranked = [for (final (index, item) in collections.indexed) (rank(item), index, item)]
      ..sort((a, b) {
        if (a.$1 != b.$1) return a.$1.compareTo(b.$1);
        final changed = (b.$3.updatedAt ?? 0).compareTo(a.$3.updatedAt ?? 0);
        return changed != 0 ? changed : a.$2.compareTo(b.$2);
      });
    return [for (final (_, _, item) in ranked) item];
  }
}
