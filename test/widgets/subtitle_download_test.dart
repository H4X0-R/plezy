import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:intl/date_symbol_data_local.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/i18n/strings.g.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/media/media_part.dart';
import 'package:plezy/media/media_source_info.dart';
import 'package:plezy/media/media_version.dart';
import 'package:plezy/models/plex/plex_subtitle_search_result.dart';
import 'package:plezy/mpv/mpv.dart';
import 'package:plezy/providers/multi_server_provider.dart';
import 'package:plezy/providers/playback_state_provider.dart';
import 'package:plezy/services/home_subtitles.dart';
import 'package:plezy/services/playback_subtitle_resolver.dart';
import 'package:plezy/services/plex_api_cache.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/services/video_volume_controller.dart';
import 'package:plezy/utils/platform_detector.dart';
import 'package:plezy/watch_together/providers/watch_together_provider.dart';
import 'package:plezy/widgets/video_controls/models/track_controls_state.dart';
import 'package:plezy/widgets/video_controls/player_chrome_controller.dart';
import 'package:plezy/widgets/video_controls/video_controls.dart';
import 'package:plezy/widgets/video_controls/widgets/player_toast_indicator.dart';
import 'package:plezy/widgets/video_controls/widgets/track_chapter_controls.dart';
import 'package:provider/provider.dart';

import '../test_helpers/backend_client_fixtures.dart';
import '../test_helpers/media_items.dart';
import '../test_helpers/multi_server_fixtures.dart';
import '../test_helpers/player_streams.dart';
import '../test_helpers/prefs.dart';
import '../test_helpers/theme.dart';

/// Custom fork: a subtitle picked in the menu is fetched after the menu closed.
void main() {
  late AppDatabase database;
  late List<String> fetched;
  late bool serverFails;
  late List<int?> turnedOn;

  /// What the search finds, those the server never comes up with, and what it
  /// has from before.
  late List<String> found;
  late Set<String> neverCome;
  late List<String> fromBefore;
  late int searches;

  /// What the container at home answers, and what it was asked for.
  late (int, String) homeSays;
  late List<String> homeAsked;
  late List<String> requests;
  late List<HomeSubtitleTrack> joined;
  late PlaybackSourceChangeOutcome homeOutcome;

  /// What failed is remembered, so each test has files of its own.
  var run = 0;
  String file(String name) => '/library/streams/$run$name';

  setUp(() async {
    LocaleSettings.setLocaleSync(AppLocale.en);
    await initializeDateFormatting('en');
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    await SettingsService.getInstance();
    TvDetectionService.debugSetAppleTVOverride(true);
    PlatformDetector.debugSetIsDesktopOSOverride(false);
    database = AppDatabase.forTesting(NativeDatabase.memory());
    PlexApiCache.initialize(database);
    fetched = [];
    serverFails = false;
    turnedOn = [];
    found = [];
    neverCome = {};
    fromBefore = [];
    searches = 0;
    homeSays = (404, 'keiner');
    homeAsked = [];
    requests = [];
    joined = [];
    homeOutcome = PlaybackSourceChangeOutcome.applied;
    run++;
  });
  tearDown(() async {
    TvDetectionService.debugSetAppleTVOverride(null);
    PlatformDetector.debugSetIsDesktopOSOverride(null);
    await database.close();
  });

  /// Lists every file fetched so far as a stream of its own, unless it is one
  /// of [neverCome].
  Future<http.Response> answer(http.Request request) async {
    if (request.method == 'PUT') requests.add('${request.url.path}?${request.url.queryParameters['subtitleStreamID']}');
    if (request.url.path.endsWith('/refresh')) {
      fetched.add('found next to the video');
      return http.Response('', 200);
    }
    if (request.url.path.startsWith('/library/parts/')) return http.Response('', 200);
    if (request.method == 'PUT') {
      if (serverFails) return http.Response('{}', 500);
      fetched.add(request.url.queryParameters['key']!);
      return http.Response('{}', 200);
    }
    if (request.url.path.endsWith('/subtitles')) {
      searches++;
      return http.Response(
        jsonEncode({
          'MediaContainer': {
            'Stream': [
              for (final (index, key) in found.indexed) {'id': index, 'key': key, 'score': 100 - index},
            ],
          },
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    }
    return http.Response(
      jsonEncode({
        'MediaContainer': {
          'Metadata': [
            {
              'ratingKey': '1',
              'type': 'movie',
              'title': 'Film',
              'Media': [
                {
                  'id': 1,
                  'Part': [
                    {
                      'id': 1,
                      'key': '/library/parts/1/file.mkv',
                      'Stream': [
                        {'id': 10, 'streamType': 1, 'codec': 'hevc'},
                        for (final (index, key) in fromBefore.indexed)
                          {'id': 50 + index, 'streamType': 3, 'codec': 'srt', 'key': '/s/$index', 'sourceKey': key},
                        for (final (index, key) in fetched.indexed)
                          if (!neverCome.contains(key) && !fromBefore.contains(key))
                            {
                              'id': 100 + index,
                              'streamType': 3,
                              'codec': 'srt',
                              'key': '/f/$index',
                              'sourceKey': key,
                              'languageCode': 'deu',
                            },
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
      headers: {'content-type': 'application/json'},
    );
  }

  Future<SubtitleDownloader> pumpControls(WidgetTester tester, {PlaybackSourceSubtitleChoice? selected}) async {
    final player = _Player();
    final volume = VideoVolumeController(player: player, settings: SettingsService.instance, initialVolume: 100);
    final chrome = PlayerChromeController();
    final toast = PlayerToastController();
    final playbackState = PlaybackStateProvider();
    final watchTogether = WatchTogetherProvider();
    addTearDown(() {
      volume.dispose();
      chrome.dispose();
      toast.dispose();
      playbackState.dispose();
      watchTogether.dispose();
    });
    final servers = testMultiServer(
      clients: [testPlexClient(serverId: ServerId('server'), handler: answer)],
    ).provider;
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          Provider<AppDatabase>.value(value: database),
          ChangeNotifierProvider<MultiServerProvider>.value(value: servers),
          ChangeNotifierProvider<PlaybackStateProvider>.value(value: playbackState),
          ChangeNotifierProvider<WatchTogetherProvider>.value(value: watchTogether),
        ],
        child: MaterialApp(
          theme: ThemeData(extensions: const [testMonoTokens]),
          home: Scaffold(
            body: PlexVideoControls(
              player: player,
              volumeController: volume,
              metadata: testMediaItem(id: '1', serverId: ServerId('server')),
              toastController: toast,
              chromeController: chrome,
              canNavigateMediaItems: false,
              availableVersions: const [
                MediaVersion(
                  id: '1',
                  parts: [MediaPart(id: '1', file: '/tv/Serie/Folge.mkv')],
                ),
              ],
              sourcePartId: 7,
              selectedSubtitleChoice: selected,
              sourceSubtitleTracks: [
                for (final (index, _) in fromBefore.indexed)
                  MediaSubtitleTrack(id: 50 + index, selected: false, forced: false),
              ],
              onPlaybackSourceChanged:
                  ({newMediaIndex, newPreset, newAudioStreamId, newSubtitleChoice, addedSubtitle}) async {
                    if (addedSubtitle is HomeSubtitleTrack) {
                      joined.add(addedSubtitle);
                      return homeOutcome;
                    }
                    turnedOn.add(newSubtitleChoice?.sourceStreamId);
                    return PlaybackSourceChangeOutcome.applied;
                  },
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    return tester
        .widget<TrackChapterControls>(find.byType(TrackChapterControls).first)
        .trackControlsState
        .onDownloadSubtitle!;
  }

  PlexSubtitleSearchResult result(String key) => PlexSubtitleSearchResult(id: 1, key: key);

  Future<void> settle(WidgetTester tester, bool Function() condition) async {
    for (var i = 0; i < 500 && !condition(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  bool shows(String text) => find.text(text).evaluate().isNotEmpty;

  /// Lets the messages go, one after the other.
  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
  }

  testWidgets('fetches the best there is and turns it on, one tap being enough', (tester) async {
    found = [file('a'), file('b')];
    final download = await pumpControls(tester);

    download(null, languageCode: 'de', id: 'de');
    download(null, languageCode: 'de', id: 'de');
    await tester.pump();
    expect(find.text('Untertitel wird geladen …'), findsOneWidget);
    await settle(tester, () => turnedOn.isNotEmpty);

    expect(searches, 1);
    expect(fetched, [file('a')]);
    expect(turnedOn, [100]);
    await finish(tester);
  });

  testWidgets('takes the next best when the server never comes up with the file', (tester) async {
    found = [file('a'), file('b'), file('c')];
    neverCome = {file('a')};
    final download = await pumpControls(tester);

    download(null, languageCode: 'de', id: 'de');
    await settle(tester, () => turnedOn.isNotEmpty);
    expect(fetched, [file('a'), file('b')]);
    expect(turnedOn, [101]);

    // It has learned from that.
    fetched.clear();
    download(null, languageCode: 'de', id: 'de');
    await settle(tester, () => turnedOn.length == 2);
    expect(fetched, [file('b')]);
    await finish(tester);
  });

  testWidgets('says so when none of them comes, after three', (tester) async {
    found = [
      for (final name in ['a', 'b', 'c', 'd']) file(name),
    ];
    neverCome = {...found};
    final download = await pumpControls(tester);

    download(null, languageCode: 'de', id: 'de');
    await settle(tester, () => shows(t.videoControls.subtitleDownloadTimedOut));
    expect(find.text(t.videoControls.subtitleDownloadTimedOut), findsOneWidget);
    expect(fetched, found.take(3));
    expect(turnedOn, isEmpty);
    await finish(tester);
  });

  testWidgets('gives up on the next best when another was picked meanwhile', (tester) async {
    found = [file('a'), file('b')];
    neverCome = {file('a')};
    final download = await pumpControls(tester);

    download(null, languageCode: 'de', id: 'de');
    await settle(tester, () => fetched.isNotEmpty);
    download(result(file('c')), languageCode: 'de', id: 'c');
    await settle(tester, () => turnedOn.isNotEmpty);
    expect(fetched, [file('a'), file('c')]);
    expect(turnedOn, [101]);
    await finish(tester);
  });

  testWidgets('one picked by hand is the only one asked for', (tester) async {
    neverCome = {file('a')};
    final download = await pumpControls(tester);

    download(result(file('a')), languageCode: 'de', id: 'a');
    await settle(tester, () => shows(t.videoControls.subtitleDownloadTimedOut));
    expect(find.text(t.videoControls.subtitleDownloadTimedOut), findsOneWidget);
    expect(searches, 0);
    expect(fetched, [file('a')]);
    await finish(tester);
  });

  testWidgets('one the server had before is turned on', (tester) async {
    fromBefore = [file('x'), file('a')];
    final download = await pumpControls(tester);

    download(result(file('a')), languageCode: 'de', id: 'a');
    await settle(tester, () => turnedOn.isNotEmpty);
    expect(turnedOn, [51]);
    await finish(tester);
  });

  testWidgets('says so when there is none, and when the server fails', (tester) async {
    final download = await pumpControls(tester);

    download(null, languageCode: 'de', id: 'de');
    await settle(tester, () => shows(t.videoControls.noSubtitlesFound));
    expect(find.text(t.videoControls.noSubtitlesFound), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    await tester.pump(const Duration(seconds: 1));

    serverFails = true;
    download(result(file('a')), languageCode: 'de', id: 'de');
    await settle(tester, () => shows(t.videoControls.subtitleDownloadFailed));
    expect(find.text(t.videoControls.subtitleDownloadFailed), findsOneWidget);

    expect(turnedOn, isEmpty);
    await finish(tester);
  });

  /// The container at home, for real, as [HomeSubtitles] opens its own
  /// connection.
  Future<void> withHome(WidgetTester tester, Future<void> Function() body) async {
    final server = (await tester.runAsync(() => HttpServer.bind(InternetAddress.loopbackIPv4, 0)))!;
    server.listen((request) async {
      homeAsked.add(await utf8.decodeStream(request));
      request.response
        ..statusCode = homeSays.$1
        ..headers.contentType = ContentType('text', 'plain', charset: 'utf-8')
        ..write(homeSays.$2);
      await request.response.close();
    });
    HomeSubtitles.debugAddress = 'http://127.0.0.1:${server.port}';
    try {
      await HttpOverrides.runWithHttpOverrides(body, _RealHttp());
    } finally {
      HomeSubtitles.debugAddress = null;
      await tester.runAsync(() => server.close(force: true));
    }
  }

  testWidgets('at home, the container comes first', (tester) async {
    homeSays = (200, '1\n00:00:01,000 --> 00:00:02,000\nHallo\n');
    found = [file('a')];
    await withHome(tester, () async {
      final download = await pumpControls(tester);
      download(null, languageCode: 'de', id: 'de');
      await settle(tester, () => joined.isNotEmpty);

      expect(jsonDecode(homeAsked.single), containsPair('datei', '/tv/Serie/Folge.mkv'));
      expect(joined.single.text, homeSays.$2);
      expect(joined.single.languageCode, 'de');
      expect(searches, 0);

      // The server is told, and chooses the file like any other pick.
      await pumpControls(tester, selected: PlaybackSourceSubtitleChoice.source(joined.single.id));
      await settle(tester, () => requests.length == 2);
      expect(requests, ['/library/metadata/1/refresh?null', '/library/parts/7?100']);
      expect(turnedOn, isEmpty);
      await finish(tester);
    });
  });

  testWidgets('the server is told about the file from home after the player was closed too', (tester) async {
    homeSays = (200, 'text');
    await withHome(tester, () async {
      final download = await pumpControls(tester);
      download(null, languageCode: 'de', id: 'de');
      await settle(tester, () => joined.isNotEmpty);
      await pumpControls(tester, selected: PlaybackSourceSubtitleChoice.source(joined.single.id));
      await tester.pumpWidget(const SizedBox());
      await settle(tester, () => requests.length == 2);
      expect(requests, ['/library/metadata/1/refresh?null', '/library/parts/7?100']);

      // Turned off again before, it stays off.
      requests.clear();
      final again = await pumpControls(tester);
      again(null, languageCode: 'de', id: 'de');
      await settle(tester, () => joined.length == 2);
      await pumpControls(tester, selected: const PlaybackSourceSubtitleChoice.off());
      await tester.pumpWidget(const SizedBox());
      await settle(tester, () => requests.length == 2);
      expect(requests, ['/library/metadata/1/refresh?null']);
      await finish(tester);
    });
  });

  testWidgets('without one at home, the server of the video is asked', (tester) async {
    found = [file('a')];
    await withHome(tester, () async {
      final download = await pumpControls(tester);
      download(null, languageCode: 'de', id: 'de');
      await settle(tester, () => turnedOn.isNotEmpty);
      expect(homeAsked, hasLength(1));
      expect(joined, isEmpty);
      expect(fetched, [file('a')]);

      // The same where the player does not take the file.
      homeSays = (200, 'text');
      homeOutcome = PlaybackSourceChangeOutcome.unavailable;
      download(null, languageCode: 'de', id: 'de');
      await settle(tester, () => turnedOn.length == 2);
      expect(joined, hasLength(1));
      expect(requests.where((request) => request.contains('refresh')), isEmpty);

      // One picked by hand is none of its business.
      download(result(file('b')), languageCode: 'de', id: 'b');
      await settle(tester, () => turnedOn.length == 3);
      expect(homeAsked, hasLength(2));
      await finish(tester);
    });
  });
}

class _Player implements Player {
  @override
  String get playerType => 'mpv';

  @override
  final PlayerState state = const PlayerState(
    playing: true,
    position: Duration(minutes: 1),
    duration: Duration(minutes: 40),
    seekable: true,
    tracks: Tracks(
      audio: [
        AudioTrack(id: '1'),
        AudioTrack(id: '2'),
      ],
    ),
  );

  @override
  final PlayerStreams streams = emptyPlayerStreams();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RealHttp extends HttpOverrides {}
