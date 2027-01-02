import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:plezy/database/app_database.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/media/media_item.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/media/media_rating.dart';
import 'package:plezy/services/cover_scores.dart';
import 'package:plezy/services/plex_api_cache.dart';
import 'package:plezy/services/plex_client.dart';

import '../test_helpers/backend_client_fixtures.dart';
import '../test_helpers/media_items.dart';

void main() {
  late Directory directory;
  late List<Uri> asked;
  late PlexClient client;
  var broken = false;

  setUp(() {
    PlexApiCache.initialize(AppDatabase.forTesting(NativeDatabase.memory()));
    directory = Directory.systemTemp.createTempSync('cover_scores');
    asked = [];
    broken = false;
    client = testPlexClient(
      serverId: ServerId('s'),
      handler: (request) async {
        asked.add(request.url);
        if (broken) return http.Response('', 500);
        final path = request.url.path;
        final rows = path.contains('/40/grandchildren')
            ? [
                for (final (id, season) in [('1', '51'), ('2', '51'), ('3', '52'), ('9', '53')])
                  {'ratingKey': id, 'type': 'episode', 'title': id, 'parentRatingKey': season},
              ]
            : path.contains('/50/children')
            ? [
                for (final id in ['2', '3', '9']) {'ratingKey': id, 'type': 'episode', 'title': id},
              ]
            : path.contains('/children') || path.contains('/items')
            ? [
                for (final id in ['1', '2', '3']) {'ratingKey': id, 'type': 'movie', 'title': id},
              ]
            : [
                for (final id in path.split('/').last.split(','))
                  {
                    'ratingKey': id,
                    'type': 'movie',
                    'title': id,
                    if (id != '9')
                      'Rating': [
                        {'image': 'imdb://image.rating', 'type': 'audience', 'value': 4.0 + int.parse(id)},
                      ],
                  },
              ];
        return http.Response(
          jsonEncode({
            'MediaContainer': {'size': rows.length, 'totalSize': rows.length, 'Metadata': rows},
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      },
    );
    addTearDown(() => directory.deleteSync(recursive: true));
  });

  MediaItem film(String id, {List<MediaRatingSource>? ratings}) =>
      testMediaItem(id: id, serverId: 's').copyWith(ratings: ratings);

  test('films are asked for together and kept for the next start', () async {
    final scores = CoverScores.forTesting(directory: directory);
    expect(scores.scoreOf(film('1'), client), isNull);
    expect(scores.scoreOf(film('2'), client), isNull);
    await scores.run();
    expect(asked, hasLength(1));
    expect(scores.scoreOf(film('1'), client)?.label, '5.0');
    expect(scores.scoreOf(film('2'), client)?.label, '6.0');

    final next = CoverScores.forTesting(directory: directory);
    next.scoreOf(film('1'), client);
    await next.run();
    expect(asked, hasLength(1), reason: 'still known');
    expect(next.scoreOf(film('1'), client)?.label, '5.0');
  });

  test('a cover that is gone is not asked for, unless another one shows the film', () async {
    final scores = CoverScores.forTesting(directory: directory);
    final (here, there) = (Object(), Object());
    scores
      ..scoreOf(film('1'), client, cover: here)
      ..scoreOf(film('2'), client, cover: here)
      ..scoreOf(film('2'), client, cover: there)
      ..gone(film('1'), here)
      ..gone(film('2'), here);
    await scores.run();
    expect(asked.single.path, endsWith('/2'));
  });

  test('a film without a rating has no score and is not asked for again', () async {
    final scores = CoverScores.forTesting(directory: directory);
    scores.scoreOf(film('9'), client);
    await scores.run();
    expect(scores.scoreOf(film('9'), client), isNull);
    await scores.run();
    expect(asked, hasLength(1));
  });

  test('a collection goes from its lowest to its highest score', () async {
    final scores = CoverScores.forTesting(directory: directory);
    final collection = testMediaItem(id: '77', serverId: 's', kind: MediaKind.collection, childCount: 3);
    scores.scoreOf(collection, client);
    await scores.run();
    expect(scores.scoreOf(collection, client)?.label, '5.0–7.0');
    final before = asked.length;
    await scores.run();
    expect(asked, hasLength(before));

    final grown = testMediaItem(id: '77', serverId: 's', kind: MediaKind.collection, childCount: 4);
    expect(scores.scoreOf(grown, client)?.label, '5.0–7.0', reason: 'shown until the new one is there');
    await scores.run();
    expect(asked.length, greaterThan(before), reason: 'another film is in it');
  });

  test('a season has the average of its episodes and is looked up again with a new one', () async {
    final scores = CoverScores.forTesting(directory: directory);
    MediaItem season(int episodes) =>
        testMediaItem(id: '50', serverId: 's', kind: MediaKind.season, childCount: episodes);
    scores.scoreOf(season(3), client);
    await scores.run();
    expect(scores.scoreOf(season(3), client)?.label, '6.5', reason: '6.0 and 7.0, the third has no rating');
    expect(asked, hasLength(2), reason: 'the episodes, then their ratings at once');
    await scores.run();
    expect(asked, hasLength(2));

    final episode = testMediaItem(id: '3', serverId: 's', kind: MediaKind.episode);
    expect(scores.scoreOf(episode, client)?.label, '7.0', reason: 'known from the season');

    scores.scoreOf(season(4), client);
    await scores.run();
    expect(asked.length, greaterThan(2));
  });

  test('when the server does not answer, the rating of the list has to do', () async {
    broken = true;
    final scores = CoverScores.forTesting(directory: directory);
    final item = film('1', ratings: const [MediaRatingSource(source: 'imdb', value: 6.4)]);
    expect(scores.scoreOf(item, client), isNull);
    await scores.run();
    expect(scores.scoreOf(item, client)?.label, '6.4');
  });

  test('episodes and shows are asked for along with films', () async {
    final scores = CoverScores.forTesting(directory: directory);
    final episode = testMediaItem(id: '3', serverId: 's', kind: MediaKind.episode);
    scores
      ..scoreOf(film('1'), client)
      ..scoreOf(episode, client);
    await scores.run();
    expect(asked, hasLength(1));
    expect(scores.scoreOf(episode, client)?.label, '7.0');
  });

  test('all seasons of a show are looked up with one list of its episodes', () async {
    final scores = CoverScores.forTesting(directory: directory);
    MediaItem season(String id) => testMediaItem(id: id, serverId: 's', kind: MediaKind.season, parentId: '40');
    for (final id in ['51', '52', '53']) {
      scores.scoreOf(season(id), client);
    }
    await scores.run();
    expect(scores.scoreOf(season('51'), client)?.label, '5.5');
    expect(scores.scoreOf(season('52'), client)?.label, '7.0');
    expect(scores.scoreOf(season('53'), client), isNull, reason: 'its episode has no rating');
    expect(asked.where((url) => url.path.contains('/40/grandchildren')), hasLength(1));
    expect(asked.where((url) => url.path.contains('/children')), isEmpty);
  });

  group('shared over the home server', () {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    test('what another device looked up is there without asking Plex', () async {
      final shared = _Shared({
        's:1': [64, 64, now, 0],
        's:50': [71, 71, now, 3],
      });
      final scores = CoverScores.forTesting(directory: directory, shared: shared);
      await scores.load();
      expect(scores.scoreOf(film('1'), client)?.label, '6.4');
      final season = testMediaItem(id: '50', serverId: 's', kind: MediaKind.season, childCount: 3);
      expect(scores.scoreOf(season, client)?.label, '7.1');
      await scores.run();
      expect(asked, isEmpty);

      final next = CoverScores.forTesting(directory: directory);
      await next.load();
      expect(next.scoreOf(film('1'), null)?.label, '6.4', reason: 'kept here as well, for the way');
    });

    test('what was looked up here goes there, also from before', () async {
      final before = CoverScores.forTesting(directory: directory);
      before.scoreOf(film('1'), client);
      await before.run();

      final shared = _Shared({
        's:2': [99, 99, now - 100, 0],
      });
      final scores = CoverScores.forTesting(directory: directory, shared: shared);
      await scores.load();
      await pumpEventQueue();
      expect(shared.sent.keys, ['s:1']);
      expect(shared.sent['s:1']!.take(2), [50, 50]);

      scores.scoreOf(film('3'), client);
      await scores.run();
      await pumpEventQueue();
      expect(shared.sent.keys, containsAll(['s:1', 's:3']));
    });

    test('out of reach, the device looks everything up itself', () async {
      final shared = _Shared({}, reachable: false);
      final scores = CoverScores.forTesting(directory: directory, shared: shared);
      final season = testMediaItem(id: '50', serverId: 's', kind: MediaKind.season, childCount: 3);
      scores
        ..scoreOf(film('1'), client)
        ..scoreOf(season, client);
      await scores.run();
      await pumpEventQueue();
      expect(scores.scoreOf(film('1'), client)?.label, '5.0');
      expect(scores.scoreOf(season, client)?.label, '6.5');
      expect(shared.sent, isEmpty);
      asked.clear();
      await scores.goRound();
      expect(asked, isEmpty, reason: 'no round through the libraries on the way');
    });

    test('a home server that hangs holds nothing up for long', () async {
      final shared = _Shared({}, hangs: true);
      final scores = CoverScores.forTesting(directory: directory, shared: shared);
      scores.scoreOf(film('1'), client);
      final watch = Stopwatch()..start();
      await scores.run();
      expect(watch.elapsedMilliseconds, lessThan(3000));
      expect(scores.scoreOf(film('1'), client)?.label, '5.0');
    });

    test('no round while another device did one lately, or on mobile data', () async {
      final scores = CoverScores.forTesting(
        directory: directory,
        shared: _Shared({}, roundAt: now - 60),
      );
      scores.scoreOf(film('1'), client);
      await scores.goRound();
      expect(asked, isEmpty);

      final mobile = CoverScores.forTesting(directory: directory, shared: _Shared({}))..onMobileData = true;
      mobile.scoreOf(film('1'), client);
      await mobile.goRound();
      expect(asked, isEmpty);
    });

    PlexClient libraries({bool nested = false}) {
      return testPlexClient(
        serverId: ServerId('s'),
        handler: (request) async {
          asked.add(request.url);
          final path = request.url.path;
          final type = request.url.queryParameters['type'];
          Map<String, Object> row(String id, String type, {String? parent, int? count, String? label}) => {
            'ratingKey': id,
            'type': type,
            'title': id,
            'parentRatingKey': ?parent,
            'childCount': ?count,
            if (label != null)
              'Label': [
                {'tag': label},
              ],
          };
          final container = path.endsWith('/library/sections')
              ? {
                  'Directory': [
                    {'key': '1', 'type': 'movie', 'title': 'Films'},
                    {'key': '2', 'type': 'show', 'title': 'Shows'},
                  ],
                }
              : {
                  'Metadata': path.endsWith('/collections')
                      ? [
                          if (nested && path.contains('/sections/1/')) ...[
                            row('70', 'collection', count: 1),
                            row('71', 'collection', count: 2, label: 'parent:70'),
                          ],
                        ]
                      : path.contains('/70/')
                      ? [row('1', 'movie')]
                      : path.contains('/71/')
                      ? [row('1', 'movie'), row('5', 'movie')]
                      : path.contains('/sections/1/')
                      ? [row('1', 'movie')]
                      : path.contains('/sections/2/')
                      ? switch (type) {
                          '2' => [row('2', 'show')],
                          '3' => [row('51', 'season', parent: '2')],
                          _ => [row('3', 'episode', parent: '51'), row('4', 'episode', parent: '51')],
                        }
                      : [
                          for (final id in path.split('/').last.split(','))
                            {
                              ...row(id, 'movie'),
                              'Rating': [
                                {'image': 'imdb://image.rating', 'type': 'audience', 'value': 4.0 + int.parse(id)},
                              ],
                            },
                        ],
                };
          final size = (container['Metadata'] ?? container['Directory'])!.length;
          return http.Response(
            jsonEncode({
              'MediaContainer': {'size': size, 'totalSize': size, ...container},
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        },
      );
    }

    test('the round finds the scores of everything and says so', () async {
      final shared = _Shared({
        's:1': [88, 88, now, 0],
      });
      final scores = CoverScores.forTesting(directory: directory, shared: shared);
      scores.scoreOf(testMediaItem(id: '2', serverId: 's', kind: MediaKind.show), libraries());
      await scores.goRound();
      expect(shared.sent.map((key, row) => MapEntry(key, row.first)), {'s:2': 60, 's:3': 70, 's:4': 80, 's:51': 75});
      expect(shared.roundSent, closeTo(now, 60));
      expect(asked.where((url) => url.path.endsWith('/1')), isEmpty, reason: 'known already');

      asked.clear();
      await scores.goRound();
      expect(asked, isEmpty, reason: 'once a day');
    });

    test('the round notices a film in a nested collection and a late rating', () async {
      final before = now - const Duration(hours: 21).inSeconds;
      final shared = _Shared({
        's:1': [50, 50, before, 0],
        's:2': [60, 60, before, 0],
        's:3': [70, 70, before, 0],
        // Found without the rating of 4, and without 5 in the nested one.
        's:51': [70, 70, before, 0],
        's:70': [50, 50, before, 1],
        's:71': [50, 50, before, 1],
      }, roundAt: before);
      final scores = CoverScores.forTesting(directory: directory, shared: shared);
      scores.scoreOf(testMediaItem(id: '2', serverId: 's', kind: MediaKind.show), libraries(nested: true));
      await scores.goRound();
      expect(shared.sent['s:51']?.first, 75);
      expect(shared.sent['s:71']?.take(2), [50, 90]);
      expect(shared.sent['s:70']?.take(2), [50, 90], reason: 'its own number of films is the same');
      expect(shared.sent.keys, isNot(contains('s:3')), reason: 'nothing new there');
    });
  });
}

class _Shared implements SharedCoverScores {
  _Shared(this.scores, {this.roundAt = 0, this.reachable = true, this.hangs = false});

  final Map<String, List<int>> scores;
  final int roundAt;
  final bool reachable;
  final bool hangs;
  final Map<String, List<int>> sent = {};
  int? roundSent;

  @override
  Future<({Map<String, dynamic> scores, int roundAt})> read() async {
    if (hangs) return Completer<({Map<String, dynamic> scores, int roundAt})>().future;
    if (!reachable) throw const SocketException('unreachable');
    return (scores: jsonDecode(jsonEncode(scores)) as Map<String, dynamic>, roundAt: roundAt);
  }

  @override
  Future<void> send(Map<String, List<int>> scores, {int? roundAt}) async {
    sent.addAll(scores);
    roundSent = roundAt ?? roundSent;
  }
}
