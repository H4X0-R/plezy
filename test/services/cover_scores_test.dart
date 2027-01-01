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
        final rows = path.contains('/50/children')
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
}
