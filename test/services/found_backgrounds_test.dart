import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:plezy/database/app_database.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/media/media_item.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/metadata_edit/metadata_edit_models.dart';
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

  test('without the home server the own background stays, and episodes ask for their show once', () async {
    final found = FoundBackgrounds.forTesting(directory: directory);
    expect(found.isKnown(film.copyWith(artPath: '/art'), client), isTrue);
    await found.find(film.copyWith(artPath: '/art'), client);
    expect(asked, isEmpty);

    final episode = testMediaItem(id: '7', serverId: 's', kind: MediaKind.episode).copyWith(grandparentId: '5');
    final other = testMediaItem(id: '8', serverId: 's', kind: MediaKind.episode).copyWith(grandparentId: '5');
    await Future.wait([found.find(episode, client), found.find(other, client)]);
    expect(asked, ['/library/metadata/5/arts']);
    expect(found.pathOf(other), 'https://pictures/best.jpg');
  });

  group('with the list of the home server', () {
    final titles = <String, Map<String, Object?>>{};
    var lists = 0;
    var listGone = false;

    setUp(() {
      lists = 0;
      listGone = false;
      titles
        ..clear()
        ..['1'] = {
          'Guid': [
            {'id': 'imdb://tt1'},
            {'id': 'tmdb://11'},
          ],
        }
        ..['2'] = {
          'Guid': [
            {'id': 'tmdb://12'},
          ],
          'Field': [
            {'locked': true, 'name': 'art'},
          ],
        }
        ..['3'] = {
          'Guid': [
            {'id': 'tmdb://99'},
          ],
        }
        ..['5'] = {
          'Guid': [
            {'id': 'tvdb://15'},
          ],
        };
      client = testPlexClient(
        serverId: ServerId('s'),
        handler: (request) async {
          asked.add(request.url.path);
          final ids = request.url.pathSegments.last.split(',');
          return http.Response(
            jsonEncode({
              'MediaContainer': {
                'Metadata': request.url.path.endsWith('/arts')
                    ? rows
                    : [
                        for (final id in ids) {'ratingKey': id, ...?titles[id]},
                      ],
              },
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        },
      );
    });

    FoundBackgrounds create() => FoundBackgrounds.forTesting(
      directory: directory,
      readList: () async {
        lists++;
        if (listGone) throw const SocketException('not at home');
        return {
          'filme': {'tmdb:11': 'https://tmdb/good.jpg', 'tmdb:12': 'https://tmdb/other.jpg'},
          'serien': {'tvdb:15': 'https://tvdb/show.jpg', 'tmdb:99': 'https://tvdb/wrong.jpg'},
        };
      },
    );
    MediaItem movie(String id, {String art = '/art/1'}) =>
        testMediaItem(id: id, serverId: 's').copyWith(artPath: art, backgroundSquarePath: '/square');

    test('replaces what Plex chose, keeps what was chosen by hand, all in one request', () async {
      final found = create();
      expect(found.isKnown(movie('1'), client), isFalse);
      await Future.wait([
        for (final id in const ['1', '2', '3']) found.find(movie(id), client),
      ]);
      expect(asked, hasLength(1));
      expect(lists, 1);
      expect(found.pathOf(movie('1')), 'https://tmdb/good.jpg');
      expect(found.pathOf(movie('2')), isNull);
      expect(found.pathOf(movie('3')), isNull, reason: 'films and shows have numbers of their own');

      final shown = found.shown(movie('1'));
      for (final aspect in const [0.5, 1.8]) {
        expect(shown.heroRotationPaths(containerAspectRatio: aspect), ['https://tmdb/good.jpg']);
        expect(shown.heroArtCandidates(containerAspectRatio: aspect), ['https://tmdb/good.jpg', '/art/1']);
      }
      expect(found.shown(movie('2')).heroBackdropPaths, ['/art/1']);
    });

    test('the shown one is marked among those of Plex, on top when it is not there', () async {
      final found = create();
      var changes = 0;
      found.revision.addListener(() => changes++);
      await found.find(movie('1'), client);
      expect(changes, 1);

      MetadataArtworkOption option(String source, {bool selected = false}) =>
          MetadataArtworkOption(id: source, thumbnailPath: '/thumb?url=$source', sourceUrl: source, selected: selected);
      List<(String, bool)> marked(List<MetadataArtworkOption> options, String id) => [
        for (final option in found.marked(options, movie(id))) (option.sourceUrl, option.selected),
      ];
      final plex = [option('metadata://bad', selected: true), option('https://elsewhere/w300/good.jpg')];
      expect(marked(plex, '1'), [('metadata://bad', false), ('https://elsewhere/w300/good.jpg', true)]);
      expect(marked([plex.first], '1'), [('https://tmdb/good.jpg', true), ('metadata://bad', false)]);
      expect(marked([plex.first], '2'), [('metadata://bad', true)], reason: 'nothing found');
    });

    test('is settled once: no request at the next start, one when Plex names another background', () async {
      await create().find(movie('1'), client);
      final next = create();
      await next.load();
      expect(next.isKnown(movie('1'), client), isTrue);
      await next.find(movie('1'), client);
      expect((asked.length, lists), (1, 1));

      titles['1']!['Field'] = [
        {'locked': true, 'name': 'art'},
      ];
      expect(next.pathOf(movie('1', art: '/art/2')), 'https://tmdb/good.jpg', reason: 'until the answer is there');
      await next.find(movie('1', art: '/art/2'), client);
      expect(asked, hasLength(2));
      expect(next.pathOf(movie('1', art: '/art/2')), isNull);
    });

    test('episodes show the background of their show', () async {
      final found = create();
      final episode = testMediaItem(
        id: '7',
        serverId: 's',
        kind: MediaKind.episode,
      ).copyWith(grandparentId: '5', grandparentArtPath: '/art/show', artPath: '/art/own');
      await found.find(episode, client);
      expect(found.shown(episode).heroRotationPaths(containerAspectRatio: 1.8), ['https://tvdb/show.jpg']);
      expect(found.shown(episode).heroArtCandidates(containerAspectRatio: 1.8), ['https://tvdb/show.jpg', '/art/show']);
    });

    test('away from home Plex decides, and that is not kept', () async {
      listGone = true;
      final found = create();
      await found.find(movie('1'), client);
      await found.find(movie('3'), client);
      expect((asked.length, lists), (0, 1), reason: 'asked for the list once');
      expect(found.isKnown(movie('1'), client), isTrue);
      expect(found.pathOf(movie('1')), isNull);

      listGone = false;
      final later = create();
      await later.find(movie('1'), client);
      expect(later.pathOf(movie('1')), 'https://tmdb/good.jpg');
    });

    test('covers on screen are looked up together, those gone are not', () async {
      final found = create();
      for (final id in const ['1', '2', '3']) {
        found.prepare(movie(id), client);
      }
      found.gone(movie('3'));
      await Future<void>.delayed(const Duration(milliseconds: 900));
      expect(asked, hasLength(1));
      expect(asked.single.split('/').last.split(',').toSet(), {'1', '2'});
      expect(found.pathOf(movie('1')), 'https://tmdb/good.jpg');
    });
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
          seen.add((item!.heroBackdropPaths.firstOrNull, searching));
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
