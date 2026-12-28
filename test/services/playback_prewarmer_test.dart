import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:plezy/database/app_database.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/media/media_item.dart';
import 'package:plezy/providers/multi_server_provider.dart';
import 'package:plezy/services/playback_prewarmer.dart';
import 'package:plezy/services/plex_api_cache.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/utils/platform_detector.dart';
import 'package:provider/provider.dart';

import '../test_helpers/backend_client_fixtures.dart';
import '../test_helpers/media_items.dart';
import '../test_helpers/multi_server_fixtures.dart';
import '../test_helpers/prefs.dart';

/// A server with a small file for every film. [holdAnswers] keeps back what it
/// says about a film, [holdData] the bytes of its file.
class _Server {
  _Server(this.files);

  static const size = 300 * 1024;
  final HttpServer files;

  /// Films whose file was asked for, one entry per request.
  final List<String> read = [];
  final Map<String, Completer<void>> holdAnswers = {};
  final Map<String, Completer<void>> holdData = {};

  static Future<_Server> start() async {
    final server = _Server(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    server.files.listen((request) async {
      final film = request.uri.pathSegments[2];
      server.read.add(film);
      final match = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(request.headers.value('range')!)!;
      final start = int.parse(match.group(1)!);
      final end = math.min(size, int.parse(match.group(2)!) + 1);
      request.response
        ..statusCode = 206
        ..persistentConnection = false
        ..headers.set('content-range', 'bytes $start-${end - 1}/$size')
        ..contentLength = end - start;
      try {
        // The head goes out at once, as with Plex; the data when it is there.
        final socket = await request.response.detachSocket();
        await socket.flush();
        await server.holdData[film]?.future;
        socket.add(Uint8List(end - start));
        await socket.close();
      } catch (_) {
        // The reader has given up.
      }
    });
    return server;
  }

  Future<http.Response> answer(http.Request request) async {
    final film = request.url.pathSegments.last;
    await holdAnswers[film]?.future;
    return http.Response(
      jsonEncode({
        'MediaContainer': {
          'Metadata': [
            {
              'ratingKey': film,
              'type': 'movie',
              'title': 'Film $film',
              'Media': [
                {
                  'id': 1,
                  'Part': [
                    {'id': 1, 'key': '/library/parts/$film/1/film.bin', 'container': 'avi'},
                  ],
                },
              ],
            },
          ],
        },
      }),
      200,
      headers: const {'content-type': 'application/json'},
    );
  }
}

/// How the reading of films ahead passes from page to page.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final prewarmer = PlaybackPrewarmer.instance;
  late _Server server;
  late AppDatabase db;
  var films = 0;

  // The isolate that reads outlives the tests, so it must not belong to the
  // clock of the first one.
  setUpAll(() async {
    await prewarmer.cache.warm((
      id: -1,
      source: Uri.parse('http://127.0.0.1:1/library/parts/0/0/none.bin'),
      headers: const {},
      position: Duration.zero,
      length: null,
      small: true,
    ));
  });

  setUp(() async {
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    await SettingsService.getInstance();
    db = AppDatabase.forTesting(NativeDatabase.memory());
    PlexApiCache.initialize(db);
  });
  tearDown(() async {
    prewarmer.cancelAll();
    TvDetectionService.debugSetAppleTVOverride(null);
    SettingsService.resetForTesting();
    await db.close();
  });

  /// Never the same twice: what one test read is still there in the next.
  MediaItem film() => testMediaItem(id: '${++films}', serverId: 'server-1');

  Future<BuildContext> page(WidgetTester tester) async {
    server = (await tester.runAsync(_Server.start))!;
    addTearDown(() => server.files.close(force: true));
    final client = testPlexClient(
      serverId: ServerId('server-1'),
      baseUrl: 'http://127.0.0.1:${server.files.port}',
      handler: server.answer,
    );
    final servers = testMultiServer(clients: [client]);
    await tester.pumpWidget(
      ChangeNotifierProvider<MultiServerProvider>.value(value: servers.provider, child: const SizedBox()),
    );
    return tester.element(find.byType(SizedBox));
  }

  Future<void> until(WidgetTester tester, bool Function() reached) async {
    for (var i = 0; i < 200 && !reached(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(reached(), isTrue);
  }

  bool isDone(MediaItem item) => prewarmer.describe(item).startsWith('fertig');

  testWidgets('a page takes over the film its card was reading', (tester) async {
    final context = await page(tester);
    final item = film();
    final others = [film(), film()];
    server.holdData[item.id] = Completer();
    prewarmer.start(context, owner: 'home', items: [item, ...others]);
    await until(tester, () => server.read.contains(item.id));

    prewarmer.start(context, owner: 'detail', items: [item]);
    prewarmer.cancel('home');
    server.holdData[item.id]!.complete();
    await until(tester, () => isDone(item));
    // Asked for once, and nothing but what the new page wants.
    expect(server.read.toSet(), {item.id});
    expect(server.read.length, lessThan(3));
  });

  testWidgets('another film on the new page ends the reading', (tester) async {
    final context = await page(tester);
    final item = film();
    final other = film();
    server.holdData[item.id] = Completer();
    prewarmer.start(context, owner: 'home', items: [item]);
    await until(tester, () => server.read.contains(item.id));
    prewarmer.start(context, owner: 'detail', items: [other]);
    await until(tester, () => isDone(other));
    expect(prewarmer.describe(item), startsWith('abgebrochen'));
    server.holdData[item.id]!.complete();
  });

  testWidgets('the card with the focus does not wait for the answer about another', (tester) async {
    final context = await page(tester);
    final slow = film();
    final focused = film();
    server.holdAnswers[slow.id] = Completer();
    prewarmer.start(context, owner: 'home', items: [slow]);
    await tester.pump();
    prewarmer.prioritize(context, owner: 'home', item: focused);
    await until(tester, () => isDone(focused));
    server.holdAnswers[slow.id]!.complete();
    await until(tester, () => isDone(slow));
  });

  testWidgets('a covered page finishes the card with the focus and drops the rest', (tester) async {
    final context = await page(tester);
    final focused = film();
    final other = film();
    server.holdData[focused.id] = Completer();
    prewarmer.start(context, owner: 'home', items: [other]);
    prewarmer.prioritize(context, owner: 'home', item: focused);
    await until(tester, () => server.read.contains(focused.id));
    prewarmer.leave('home');
    server.holdData[focused.id]!.complete();
    await until(tester, () => isDone(focused));
    expect(isDone(other), isFalse);
  });

  testWidgets('focus has to rest, on a TV, and a video ends the wait', (tester) async {
    final context = await page(tester);
    final passed = film();
    final rested = film();
    prewarmer.focusOn(context, rested, from: 'card');
    await tester.pump(const Duration(seconds: 1));
    expect(prewarmer.describe(rested), contains('nicht angefragt'));

    TvDetectionService.debugSetAppleTVOverride(true);
    prewarmer.focusOn(context, rested, from: 'card');
    prewarmer.cancelAll();
    await tester.pump(const Duration(seconds: 1));
    expect(prewarmer.describe(rested), contains('nicht angefragt'));

    prewarmer.focusOn(context, rested, from: 'card');
    prewarmer.focusLeft('card');
    await tester.pump(const Duration(seconds: 1));
    expect(prewarmer.describe(rested), contains('nicht angefragt'));

    prewarmer.focusOn(context, passed, from: 'other card');
    await tester.pump(const Duration(milliseconds: 300));
    prewarmer.focusOn(context, rested, from: 'card');
    // The card before may report late that the focus has left it.
    prewarmer.focusLeft('other card');
    await tester.pump(const Duration(milliseconds: 600));
    await until(tester, () => isDone(rested));
    expect(prewarmer.describe(rested), contains('Kachel im Fokus'));
    expect(prewarmer.describe(passed), contains('nicht angefragt'));
  });

  testWidgets('says when the file itself took its time', (tester) async {
    final context = await page(tester);
    final item = film();
    server.holdData[item.id] = Completer();
    prewarmer.start(context, owner: 'home', items: [item]);
    await until(tester, () => server.read.contains(item.id));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 500)));
    server.holdData[item.id]!.complete();
    await until(tester, () => isDone(item));
    expect(prewarmer.describe(item), contains('Daten erst nach 0,'));
  });
}
