import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/media/media_part.dart';
import 'package:plezy/media/media_version.dart';
import 'package:plezy/services/home_subtitles.dart';

void main() {
  late HttpServer server;
  late List<Object?> asked;
  late (int, String) says;

  setUp(() async {
    asked = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      asked.add('${request.method} ${request.uri}');
      asked.add(jsonDecode(await utf8.decodeStream(request)));
      request.response
        ..statusCode = says.$1
        ..headers.contentType = ContentType('application', 'x-subrip', charset: 'utf-8')
        ..write(says.$2);
      await request.response.close();
    });
    HomeSubtitles.debugAddress = 'http://127.0.0.1:${server.port}';
  });
  tearDown(() async {
    HomeSubtitles.debugAddress = null;
    await server.close(force: true);
  });

  Future<HomeSubtitleAnswer> fetch({String? file = '/tv/Serie/S01E02 ä.mkv'}) => HomeSubtitles.fetch(
    version: MediaVersion(
      id: '1',
      parts: [MediaPart(id: '1', file: file)],
    ),
    isMovie: false,
    season: 1,
    episode: 2,
    languageCode: 'de',
  );

  test('names the file and gets the text', () async {
    says = (200, '1\n00:00:01,000 --> 00:00:02,000\nHallo äöü\n');
    final answer = await fetch();
    expect(answer.text, says.$2);
    expect(asked, [
      'POST /laden',
      {'datei': '/tv/Serie/S01E02 ä.mkv', 'art': 'episode', 'staffel': 1, 'folge': 2, 'sprache': 'de'},
    ]);
  });

  test('tells why there is none, in the words of the server', () async {
    for (final (status, text, why) in [
      (404, 'keiner', 'keiner'),
      (429, 'limit', 'limit'),
      (500, '<html>Fehler</html>', 'Antwort 500'),
      (200, ' ', 'Antwort 200'),
    ]) {
      says = (status, text);
      final answer = await fetch();
      expect((answer.text, answer.why), (null, why));
    }
  });

  test('does without when it cannot be reached or has nothing to go by', () async {
    expect((await fetch(file: null)).why, 'ohne Dateinamen');
    expect(asked, isEmpty);
    await server.close(force: true);
    expect((await fetch()).why, 'nicht erreicht');
  });

  test('is asked only for a video that plays at home', () {
    HomeSubtitles.debugAddress = null;
    const near = HomeSubtitles.isNearAddress;
    expect(near('https://10-1-1-3.abc.plex.direct:32400'), isTrue);
    expect(near('http://10.1.1.3:32400'), isTrue);
    expect(near('https://84-12-3-4.abc.plex.direct:32400'), isFalse);
    expect(near('https://plex.example.com'), isFalse);
  });
}
