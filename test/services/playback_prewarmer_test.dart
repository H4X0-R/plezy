import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:plezy/database/app_database.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/media/media_item.dart';
import 'package:plezy/mpv/mpv.dart' show Player;
import 'package:plezy/mpv/player/player_native.dart';
import 'package:plezy/providers/multi_server_provider.dart';
import 'package:plezy/providers/offline_mode_provider.dart';
import 'package:plezy/services/playback_prewarmer.dart';
import 'package:plezy/services/plex_api_cache.dart';
import 'package:plezy/services/plex_client.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/services/spare_player.dart';
import 'package:plezy/utils/device_channel.dart';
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

  String title = 'Film';

  /// Films the server was asked about, one entry per request.
  final List<String> asked = [];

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
    asked.add(film);
    await holdAnswers[film]?.future;
    return http.Response(
      jsonEncode({
        'MediaContainer': {
          'Metadata': [
            {
              'ratingKey': film,
              'type': 'movie',
              'title': '$title $film',
              'Media': [
                {
                  'id': 1,
                  'Part': [
                    {
                      'id': 1,
                      'key': '/library/parts/$film/1/film.bin',
                      'container': 'avi',
                      'exists': true,
                      'accessible': true,
                      'Stream': [
                        {'id': 1, 'streamType': 1, 'codec': 'mpeg4'},
                      ],
                    },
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

/// Widget tests answer every request themselves otherwise.
class _RealHttp extends HttpOverrides {}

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

  testWidgets('a film that starts is read on for the player, any other is not', (tester) async {
    final context = await page(tester);
    final item = film();
    server.holdData[item.id] = Completer();
    prewarmer.start(context, owner: 'home', items: [item, film()]);
    await until(tester, () => server.read.contains(item.id));
    prewarmer
      ..videoStarts(item)
      // The player page says so again, and the one below is left.
      ..videoStarts()
      ..cancel('home');
    await until(tester, () => !prewarmer.describe(item).contains(' 0,0 MB'));
    final address = (await tester.runAsync(() => prewarmer.addressAhead(item)))!;
    final bytes = tester.runAsync(() async {
      final client = HttpOverrides.runWithHttpOverrides(HttpClient.new, _RealHttp());
      final request = await client.getUrl(address);
      final response = await request.close();
      final length = await response.fold(0, (sum, chunk) => sum + chunk.length);
      client.close();
      return length;
    });
    server.holdData[item.id]!.complete();
    expect(await bytes, greaterThan(0));
    await until(tester, () => isDone(item));
    expect(server.read.toSet(), {item.id});

    final started = film();
    final reading = film();
    server.holdData[reading.id] = Completer();
    prewarmer.start(context, owner: 'home', items: [reading]);
    await until(tester, () => server.read.contains(reading.id));
    prewarmer.videoStarts(started);
    await until(tester, () => prewarmer.describe(reading).startsWith('abgebrochen'));
    server.holdData[reading.id]!.complete();
  });

  group('a server outside the home network', () {
    const linkChanges = EventChannel('dev.fluttercommunity.plus/connectivity_status');
    MockStreamHandlerEventSink? linkSink;
    setUpAll(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
        linkChanges,
        MockStreamHandler.inline(
          onListen: (_, sink) {
            linkSink = sink;
          },
        ),
      ),
    );

    Future<(BuildContext, PlexClient)> away(WidgetTester tester, List<ConnectivityResult> links) async {
      server = (await tester.runAsync(_Server.start))!;
      addTearDown(() => server.files.close(force: true));
      final client = testPlexClient(
        serverId: ServerId('server-1'),
        // Reached here, but no address of a home network.
        baseUrl: 'http://localhost.:${server.files.port}',
        handler: server.answer,
      );
      final servers = testMultiServer(clients: [client]);
      final offlineMode = OfflineModeProvider(servers.manager)..applyConnectivityResults(links);
      addTearDown(offlineMode.dispose);
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<MultiServerProvider>.value(value: servers.provider),
            ChangeNotifierProvider<OfflineModeProvider>.value(value: offlineMode),
          ],
          child: const SizedBox(),
        ),
      );
      return (tester.element(find.byType(SizedBox)), client);
    }

    // The first here: the reader listens from then on, on the clock of this test.
    testWidgets('is not read on from once the Wi-Fi is gone', (tester) async {
      final (context, _) = await away(tester, [ConnectivityResult.wifi]);
      final item = film();
      server.holdData[item.id] = Completer();
      prewarmer.start(context, owner: 'detail', items: [item]);
      await until(tester, () => server.read.contains(item.id));
      linkSink!.success(['wifi', 'vpn']);
      await tester.pump();
      expect(prewarmer.describe(item), isNot(startsWith('abgebrochen')));
      linkSink!.success(['mobile']);
      await until(tester, () => prewarmer.describe(item).startsWith('abgebrochen'));
      server.holdData[item.id]!.complete();
    });

    for (final link in [ConnectivityResult.wifi, ConnectivityResult.ethernet]) {
      testWidgets('is read ahead from over ${link.name}', (tester) async {
        final (context, _) = await away(tester, [link]);
        final item = film();
        prewarmer.start(context, owner: 'detail', items: [item]);
        await until(tester, () => isDone(item));
        expect(server.read, contains(item.id));
      });
    }

    testWidgets('is left alone on mobile data and on an unknown link', (tester) async {
      for (final links in [
        [ConnectivityResult.mobile],
        [ConnectivityResult.mobile, ConnectivityResult.vpn],
        [ConnectivityResult.other],
      ]) {
        final (context, _) = await away(tester, links);
        final item = film();
        prewarmer.start(context, owner: 'detail', items: [item]);
        await until(tester, () => !isDone(item) && RegExp('Mobilfunk|ohne WLAN').hasMatch(prewarmer.describe(item)));
        expect(server.read, isEmpty);
      }
    });

    testWidgets('is left alone through the relay', (tester) async {
      final (context, client) = await away(tester, [ConnectivityResult.wifi]);
      client.goesThroughRelay = () => true;
      final item = film();
      prewarmer.start(context, owner: 'detail', items: [item]);
      await until(tester, () => prewarmer.describe(item).contains('Relay'));
      expect(server.read, isEmpty);
    });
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

  testWidgets('a page reads what the mouse rests on', (tester) async {
    final context = await page(tester);
    final first = film();
    final episode = film();
    prewarmer.start(context, owner: 'detail', items: [first]);
    prewarmer.focusOn(context, episode, owner: 'detail', rest: const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 100));
    prewarmer.focusOn(context, null, owner: 'detail');
    await tester.pump(const Duration(milliseconds: 400));
    expect(prewarmer.describe(episode), contains('nicht angefragt'));
    prewarmer.focusOn(context, episode, owner: 'detail', rest: const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 250));
    await until(tester, () => isDone(episode) && isDone(first));
  });

  testWidgets('the trailer comes last, and asking for the film again keeps it', (tester) async {
    final context = await page(tester);
    final first = film();
    final episode = film();
    final trailer = film();
    server.holdData[first.id] = Completer<void>();
    prewarmer.start(context, owner: 'detail', items: [first]);
    await until(tester, () => server.read.contains(first.id));
    prewarmer.addTrailer(context, owner: 'detail', trailer: trailer);
    prewarmer.addTrailer(context, owner: 'another page', trailer: film());
    prewarmer.start(context, owner: 'detail', items: [episode]);
    server.holdData[first.id]!.complete();
    await until(tester, () => isDone(trailer));
    expect(isDone(episode), isTrue);
    expect(server.asked, [first.id, episode.id, trailer.id]);
  });

  testWidgets('a menu that offers to play from the beginning has that read', (tester) async {
    final context = await page(tester);
    final begun = film().copyWith(viewOffsetMs: 600000);
    final fresh = film();
    prewarmer.start(context, owner: 'home', items: [begun]);
    await until(tester, () => isDone(begun));
    expect(prewarmer.describe(begun), contains('Stelle 10:00'));
    prewarmer.menuOpened(context, fresh);
    prewarmer.menuOpened(context, begun);
    await until(tester, () => isDone(begun) && !prewarmer.describe(begun).contains('Stelle'));
    expect(prewarmer.describe(fresh), contains('nicht angefragt'));
  });

  testWidgets('a place seconds away is read anew', (tester) async {
    final context = await page(tester);
    final item = film().copyWith(viewOffsetMs: 600000);
    prewarmer.start(context, owner: 'home', items: [item]);
    await until(tester, () => isDone(item));
    prewarmer.start(context, owner: 'detail', items: [item.copyWith(viewOffsetMs: 596000)]);
    await until(tester, () => isDone(item) && prewarmer.describe(item).contains('Stelle 9:56'));
  });

  testWidgets('tells the address an item plays from memory at, once that is read', (tester) async {
    final context = await page(tester);
    final item = film();
    expect(await tester.runAsync(() => prewarmer.addressAhead(item)), isNull);
    prewarmer.start(context, owner: 'home', items: [item]);
    await until(tester, () => isDone(item));
    final address = await tester.runAsync(() => prewarmer.addressAhead(item));
    expect(address!.host, '127.0.0.1');
    expect(address.port, isNot(server.files.port));
    // The player gets the very same when it opens the item.
    expect(await tester.runAsync(() => prewarmer.addressAhead(item)), address);
  });

  testWidgets('a trailer is read on its own when nothing else is left', (tester) async {
    final context = await page(tester);
    final trailer = film();
    prewarmer.addTrailer(context, owner: 'detail', trailer: trailer);
    await until(tester, () => isDone(trailer));
  });

  testWidgets('what the server said when it was read ahead serves the start', (tester) async {
    final context = await page(tester);
    final item = film();
    prewarmer.start(context, owner: 'home', items: [item]);
    await until(tester, () => isDone(item));
    expect(server.asked, [item.id]);
    await tester.runAsync(() => db.customStatement('UPDATE api_cache SET cached_at = cached_at - 600'));
    final client = context.read<MultiServerProvider>().getPlexClientForServer(ServerId('server-1'))!;

    prewarmer.acceptAnswerFor(item);
    await tester.runAsync(() => client.getVideoPlaybackData(item.id));
    expect(server.asked, hasLength(1));
    // Once only: a second try asks.
    await tester.runAsync(() => client.getVideoPlaybackData(item.id));
    expect(server.asked, hasLength(2));
  });

  group('an answer from hours ago', () {
    late PlexClient client;

    /// Reads a film ahead and lets [hours] pass.
    Future<MediaItem> readAhead(WidgetTester tester, {required int hours}) async {
      final context = await page(tester);
      client = context.read<MultiServerProvider>().getPlexClientForServer(ServerId('server-1'))!;
      final item = film();
      prewarmer.start(context, owner: 'home', items: [item]);
      await until(tester, () => isDone(item));
      await tester.runAsync(() => db.customStatement('UPDATE api_cache SET cached_at = cached_at - ${hours * 3600}'));
      prewarmer.debugAgeAnswers(Duration(hours: hours));
      prewarmer.acceptAnswerFor(item);
      return item;
    }

    /// Whether the start of [item] has its data while the server is silent.
    Future<bool> startsWithoutAnswer(WidgetTester tester, MediaItem item) async {
      final silence = server.holdAnswers[item.id] = Completer();
      final started = await tester.runAsync(() async {
        final data = client.getVideoPlaybackData(item.id);
        final inTime = await Future.any([
          data.then((data) => data.hasValidVideoUrl),
          Future.delayed(const Duration(milliseconds: 1800), () => false),
        ]);
        silence.complete();
        expect((await data).hasValidVideoUrl, isTrue);
        return inTime;
      });
      return started!;
    }

    testWidgets('stands in for a server that does not answer, once', (tester) async {
      final item = await readAhead(tester, hours: 2);
      expect(await startsWithoutAnswer(tester, item), isTrue);
      expect(server.asked, hasLength(2), reason: 'the server was asked all the same');
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.runAsync(() => db.customStatement('UPDATE api_cache SET cached_at = cached_at - 7200'));
      expect(await startsWithoutAnswer(tester, item), isFalse, reason: 'a second try waits');
    });

    testWidgets('is not used when the server answers', (tester) async {
      final item = await readAhead(tester, hours: 2);
      server.title = 'New';
      await tester.runAsync(() => client.getVideoPlaybackData(item.id));
      expect(server.asked, hasLength(2));
      final row = await tester.runAsync(() => db.customSelect('SELECT data FROM api_cache').getSingle());
      expect(row!.data['data'], contains('New'));
    });

    testWidgets('is too old after half a day', (tester) async {
      final item = await readAhead(tester, hours: 13);
      expect(await startsWithoutAnswer(tester, item), isFalse);
    });

    testWidgets('does not count once the server decides about the tracks', (tester) async {
      await SettingsService.instance.write(SettingsService.followServerTrackSelections, true);
      final item = await readAhead(tester, hours: 2);
      expect(await startsWithoutAnswer(tester, item), isFalse);
    });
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

  group('on a TV the film in focus stands by', () {
    const channel = MethodChannel('com.plezy/mpv_player');
    const events = MethodChannel('com.plezy/mpv_player/events');
    final calls = <MethodCall>[];
    Map<String, String> properties = const {};
    String? refusal;

    List<String> loads() => [
      for (final call in calls)
        if (call.method == 'command')
          if ((call.arguments as Map)['args'] case final List<Object?> args when args.first == 'loadfile')
            '${args[1]} ${args.last}',
    ];
    int stops() => calls.where((call) => '${(call.arguments as Map?)?['args']}' == '[stop]').length;

    setUp(() async {
      calls.clear();
      prewarmer.debugForgetWarmUp();
      refusal = null;
      properties = {'start-standby-ready': 'yes', 'current-vo': 'mediacodec', 'hwdec-current': 'mediacodec'};
      SparePlayer.debugOnTv = true;
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return switch (call.method) {
          'initialize' || 'isInitialized' => true,
          'standBy' => refusal,
          'getProperty' => properties[(call.arguments as Map)['name']],
          'command' when ((call.arguments as Map)['args'] as List).first == 'loadfile' => {
            'playlistEntryId': loads().length,
          },
          _ => null,
        };
      });
      messenger.setMockMethodCallHandler(events, (call) async => null);
      addTearDown(() {
        SparePlayer.debugOnTv = null;
        messenger.setMockMethodCallHandler(channel, null);
        messenger.setMockMethodCallHandler(events, null);
      });
    });

    Future<BuildContext> tvPage(WidgetTester tester) async {
      final context = await page(tester);
      SparePlayer.instance.prepare(size: const Size(1920, 1080), devicePixelRatio: 1);
      await tester.pump(const Duration(seconds: 2));
      return context;
    }

    /// What the page would get. No spare may be left for the next test.
    Future<Player?> taken(WidgetTester tester) async {
      Player? player;
      var done = false;
      unawaited(
        SparePlayer.instance.take().then((spare) {
          player = spare;
          done = true;
        }),
      );
      await until(tester, () => done);
      return player;
    }

    /// The next player waits for the last one to be gone.
    Future<void> retire(WidgetTester tester, Player? player) async {
      var done = player == null;
      unawaited(player?.dispose().whenComplete(() => done = true));
      await until(tester, () => done);
    }

    Future<void> standsBy(WidgetTester tester, int count) async {
      await until(tester, () => loads().length == count);
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump();
    }

    testWidgets('once it is read, and the page finds it there', (tester) async {
      final context = await tvPage(tester);
      final item = film();
      prewarmer.start(context, owner: 'detail', items: [item]);
      await standsBy(tester, 1);
      expect(loads().single, allOf(startsWith('http://127.0.0.1:'), contains('start-standby=yes')));
      // The same again changes nothing.
      prewarmer.start(context, owner: 'detail', items: [item]);
      await tester.pump(const Duration(seconds: 1));
      expect(loads(), hasLength(1));

      // The pages behind the player put their things away.
      prewarmer
        ..videoStarts(item)
        ..cancel('detail')
        ..cancelAll();
      await tester.pump();
      expect(stops(), 0);
      final player = await taken(tester);
      expect((player! as PlayerNative).isStandingBy, isTrue);
      expect(SparePlayer.instance.standByNote(used: true), startsWith('ja, seit '));
      await retire(tester, player);
    });

    testWidgets('only the one meant, and no longer than that', (tester) async {
      final context = await tvPage(tester);
      final items = [film(), film()];
      prewarmer.start(context, owner: 'home', items: items);
      await until(tester, () => items.every(isDone));
      // Of a list the first, until the focus says otherwise.
      await standsBy(tester, 1);
      prewarmer.prioritize(context, owner: 'home', item: items.first);
      await standsBy(tester, 1);
      prewarmer.prioritize(context, owner: 'home', item: items.last);
      await standsBy(tester, 2);
      expect(stops(), 1);
      // Loaded again, the page still means the one in focus.
      prewarmer.start(context, owner: 'home', items: items);
      await standsBy(tester, 2);
      expect(stops(), 1);
      prewarmer.cancel('home');
      await tester.pump();
      expect(stops(), 2);
      await retire(tester, await taken(tester));
    });

    testWidgets('not for ever, and not against the device', (tester) async {
      final context = await tvPage(tester);
      prewarmer.start(context, owner: 'detail', items: [film()]);
      await standsBy(tester, 1);
      await tester.pump(const Duration(minutes: 11));
      expect(stops(), 1);

      properties = {...properties, 'current-vo': 'gpu-next'};
      prewarmer.start(context, owner: 'other', items: [film()]);
      await standsBy(tester, 2);
      expect(stops(), 2);
      expect(SparePlayer.instance.standByNote(used: false), contains('gpu-next'));

      refusal = 'nur 120 MB frei';
      final item = film();
      prewarmer.start(context, owner: 'third', items: [item]);
      await until(tester, () => SparePlayer.instance.standByNote(used: false) == 'nein, nur 120 MB frei');
      expect(isDone(item), isTrue);
      expect(loads(), hasLength(2));
      await retire(tester, await taken(tester));
    });

    testWidgets('unless it is switched off or the page would open it otherwise', (tester) async {
      for (final pref in [SettingsService.filmStandsBy, SettingsService.matchContentFrameRate]) {
        final context = await tvPage(tester);
        await SettingsService.instance.write(pref, pref == SettingsService.matchContentFrameRate);
        final item = film();
        prewarmer.start(context, owner: 'detail$pref', items: [item]);
        await until(tester, () => isDone(item));
        await tester.pump(const Duration(milliseconds: 200));
        expect(loads(), isEmpty);
        await SettingsService.instance.write(pref, pref != SettingsService.matchContentFrameRate);
        await retire(tester, await taken(tester));
      }
    });
  });

  group('a tiny 4K HDR picture is decoded ahead', () {
    const pictures = MethodChannel('plezy/tv_warm_up');
    late List<String> calls;
    late Completer<int?> decoded;

    void answer(MethodChannel channel, Future<Object?> Function(MethodCall call)? handler) =>
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, handler);

    /// An answer takes several turns to come through.
    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 5; i++) {
        await tester.pump();
      }
    }

    setUp(() {
      calls = [];
      prewarmer.debugForgetWarmUp();
      answer(deviceChannel, (call) async {
        if (call.method != 'warmUpPlayer') return null;
        calls.add('player');
        return {'total': 794, 'decoder': 134};
      });
      answer(pictures, (call) async {
        calls.add(call.method);
        if (call.method == 'start') return (decoded = Completer()).future;
        decoded.complete(null);
        return null;
      });
    });
    tearDown(() {
      answer(deviceChannel, null);
      answer(pictures, null);
      prewarmer.debugForgetWarmUp();
    });

    testWidgets('after the player, once, on a TV', (tester) async {
      TvDetectionService.debugSetAppleTVOverride(true);
      final context = await page(tester);
      prewarmer.start(context, owner: 'home', items: const []);
      await settle(tester);
      expect(calls, ['player', 'start']);
      expect(prewarmer.playerWarmUp, '794 ms (Decoder 134 ms), 4K-Bild lief noch');
      decoded.complete(1480);
      await settle(tester);
      expect(prewarmer.playerWarmUp, '794 ms (Decoder 134 ms), 4K-Bild 1480 ms vor 0 min');
      prewarmer.start(context, owner: 'home', items: const []);
      await settle(tester);
      expect(calls, ['player', 'start']);
    });

    testWidgets('a video stops it, waits for that, and it is made up for later', (tester) async {
      TvDetectionService.debugSetAppleTVOverride(true);
      final context = await page(tester);
      prewarmer.start(context, owner: 'home', items: const []);
      await settle(tester);
      var ready = false;
      unawaited(prewarmer.untilPlayerLoaded().then((_) => ready = true));
      await settle(tester);
      expect(ready, isFalse);
      prewarmer.videoStarts();
      await settle(tester);
      expect(calls, ['player', 'start', 'stop']);
      expect(ready, isTrue);
      expect(prewarmer.playerWarmUp, '794 ms (Decoder 134 ms), 4K-Bild abgebrochen');

      prewarmer.start(context, owner: 'home', items: const []);
      await settle(tester);
      expect(calls, ['player', 'start', 'stop', 'start']);
      decoded.complete(300);
      await settle(tester);
    });

    testWidgets('leaving a page does not stop it', (tester) async {
      TvDetectionService.debugSetAppleTVOverride(true);
      final context = await page(tester);
      prewarmer.start(context, owner: 'home', items: const []);
      await settle(tester);
      prewarmer.cancel('home');
      await settle(tester);
      expect(calls, ['player', 'start']);
      decoded.complete(300);
      await settle(tester);
    });

    testWidgets('never on a phone', (tester) async {
      final context = await page(tester);
      prewarmer.start(context, owner: 'home', items: const []);
      await settle(tester);
      prewarmer.videoStarts();
      await settle(tester);
      expect(calls, ['player']);
    });

    test('and only the TV build carries it', () {
      const name = 'res/raw/warm_up_picture.h265';
      final data = File('android/app/src/tv/$name').readAsBytesSync();
      final units = [
        for (var i = 0; i + 4 < data.length; i++)
          if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 0 && data[i + 3] == 1) (data[i + 4] >> 1) & 0x3F,
      ];
      // Parameter sets, notes on the light, a whole picture and three that repeat it.
      expect(units, [32, 33, 34, 39, 39, 20, 1, 1, 1]);
      expect(File('android/app/src/main/$name').existsSync(), isFalse);
      expect(File('android/app/src/phone/$name').existsSync(), isFalse);
    });
  });
}
