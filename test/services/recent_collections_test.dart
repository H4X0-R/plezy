import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/media/library_query.dart';
import 'package:plezy/media/media_item.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/media/media_server_client.dart';
import 'package:plezy/services/recent_collections.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/utils/media_server_http_client.dart';

import '../test_helpers/media_items.dart';
import '../test_helpers/prefs.dart';

void main() {
  setUp(() async {
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    await SettingsService.getInstance();
  });

  const films = RecentCollections(profileId: 'p', serverId: 's', libraryId: '1');

  MediaItem collection(String id, [int? updatedAt]) =>
      testMediaItem(id: id, serverId: 's', kind: MediaKind.collection, title: id).copyWith(updatedAt: updatedAt);

  List<String> ids(List<MediaItem> items) => [for (final item in items) item.id];

  test('the last used come first, then the last changed, then the order of the server', () async {
    final all = [collection('a'), collection('b', 10), collection('c', 30), collection('d'), collection('e', 20)];
    expect(ids(films.sort(all)), ['c', 'e', 'b', 'a', 'd']);

    await films.used('d');
    await films.used('b');
    expect(ids(films.sort(all)), ['b', 'd', 'c', 'e', 'a']);

    await films.used('d');
    expect(ids(films.sort(all)), ['d', 'b', 'c', 'e', 'a']);
  });

  test('every library and profile has its own', () async {
    final all = [collection('a'), collection('b')];
    await films.used('b');
    for (final other in const [
      RecentCollections(profileId: 'p', serverId: 's', libraryId: '2'),
      RecentCollections(profileId: 'q', serverId: 's', libraryId: '1'),
      RecentCollections(profileId: null, serverId: 's', libraryId: '1'),
    ]) {
      expect(ids(other.sort(all)), ['a', 'b']);
    }
    expect(ids(films.sort(all)), ['b', 'a']);
  });

  for (final exact in [true, false]) {
    test('all pages are loaded, ${exact ? 'with' : 'without'} an exact total', () async {
      await films.used('730');
      final client = _Client(731, exact: exact);
      final page = await films.load(client);
      expect(page.items, hasLength(731));
      expect(page.totalCount, 731);
      expect(page.items.first.id, '730');
      expect(page.items[1].id, '0');
      expect(client.starts.toSet(), hasLength(client.starts.length));
    });
  }

  test('a library without collections', () async {
    expect((await films.load(_Client(0, exact: true))).items, isEmpty);
  });
}

class _Client implements MediaServerClient {
  _Client(this.count, {required this.exact});

  final int count;
  final bool exact;
  final List<int> starts = [];

  @override
  Future<LibraryPage<MediaItem>> fetchCollectionsPage(
    String libraryId, {
    int? start,
    int? size,
    AbortController? abort,
  }) async {
    starts.add(start!);
    final items = [
      for (var i = start; i < count && i < start + size!; i++)
        testMediaItem(id: '$i', serverId: 's', kind: MediaKind.collection),
    ];
    final total = exact ? count : fallbackPageTotal(offset: start, itemCount: items.length, requestedSize: size);
    return LibraryPage(items: items, totalCount: total, offset: start);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
