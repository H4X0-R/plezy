import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:plezy/database/app_database.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/services/found_backgrounds.dart';
import 'package:plezy/services/plex_api_cache.dart';
import 'package:plezy/services/plex_client.dart';
import 'package:plezy/widgets/found_background_builder.dart';

import '../test_helpers/backend_client_fixtures.dart';
import '../test_helpers/media_items.dart';

void main() {
  late Directory directory;
  late List<String> asked;
  late PlexClient client;
  var broken = false;
  List<Map<String, Object?>> rows = [];

  setUp(() {
    PlexApiCache.initialize(AppDatabase.forTesting(NativeDatabase.memory()));
    directory = Directory.systemTemp.createTempSync('backgrounds');
    asked = [];
    broken = false;
    rows = [
      {'key': 'metadata://no-address', 'ratingKey': 'x'},
      {'key': 'https://pictures/best.jpg', 'thumb': 'https://pictures/small.jpg', 'selected': false},
      {'key': '/library/metadata/1/file?url=second', 'selected': false},
    ];
    client = testPlexClient(
      serverId: ServerId('s'),
      handler: (request) async {
        asked.add(request.url.path);
        if (broken) return http.Response('', 500);
        return http.Response(
          jsonEncode({
            'MediaContainer': {'size': rows.length, 'Metadata': rows},
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      },
    );
    addTearDown(() => directory.deleteSync(recursive: true));
  });

  final film = testMediaItem(id: '1', serverId: 's');

  test('the first background on offer is taken and kept for the next start', () async {
    final found = FoundBackgrounds.forTesting(directory: directory);
    expect(found.isKnown(film, client), isFalse);
    await found.find(film, client);
    expect(asked, ['/library/metadata/1/arts']);
    expect(found.pathOf(film), 'https://pictures/best.jpg');

    final next = FoundBackgrounds.forTesting(directory: directory);
    await next.find(film, client);
    expect(asked, hasLength(1), reason: 'still known');
    expect(next.pathOf(film), 'https://pictures/best.jpg');
  });

  test('a chosen background stays, and episodes ask for their show once', () async {
    final found = FoundBackgrounds.forTesting(directory: directory);
    await found.find(film.copyWith(artPath: '/art'), client);
    expect(asked, isEmpty);

    final episode = testMediaItem(id: '7', serverId: 's', kind: MediaKind.episode).copyWith(grandparentId: '5');
    final other = testMediaItem(id: '8', serverId: 's', kind: MediaKind.episode).copyWith(grandparentId: '5');
    await Future.wait([found.find(episode, client), found.find(other, client)]);
    expect(asked, ['/library/metadata/5/arts']);
    expect(found.pathOf(other), 'https://pictures/best.jpg');
  });

  test('none is remembered as such, a failure is not', () async {
    final found = FoundBackgrounds.forTesting(directory: directory);
    broken = true;
    await found.find(film, client);
    expect(found.isKnown(film, client), isFalse);

    broken = false;
    rows = [];
    await found.find(film, client);
    expect(found.isKnown(film, client), isTrue);
    expect(found.pathOf(film), isNull);
    final before = asked.length;
    await found.find(film, client);
    expect(asked, hasLength(before));
  });

  testWidgets('the background arrives after the search', (tester) async {
    FoundBackgrounds.instance.directory = directory;
    final seen = <(String?, bool)>[];
    await tester.pumpWidget(
      FoundBackgroundBuilder(
        item: film,
        client: client,
        builder: (context, item, searching) {
          seen.add((item!.artPath, searching));
          return const SizedBox();
        },
      ),
    );
    // Files and answers need real time, what follows them needs a frame.
    for (var i = 0; i < 100 && seen.length < 2; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(seen, [(null, true), ('https://pictures/best.jpg', false)]);
  });
}
