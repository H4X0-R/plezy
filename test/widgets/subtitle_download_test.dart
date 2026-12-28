import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:intl/date_symbol_data_local.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/i18n/strings.g.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/models/plex/plex_subtitle_search_result.dart';
import 'package:plezy/mpv/mpv.dart';
import 'package:plezy/providers/multi_server_provider.dart';
import 'package:plezy/providers/playback_state_provider.dart';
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
  });
  tearDown(() async {
    TvDetectionService.debugSetAppleTVOverride(null);
    PlatformDetector.debugSetIsDesktopOSOverride(null);
    await database.close();
  });

  /// Lists every file fetched so far as a stream of its own.
  Future<http.Response> answer(http.Request request) async {
    if (request.method == 'PUT') {
      if (serverFails) return http.Response('{}', 500);
      fetched.add(request.url.queryParameters['key']!);
      return http.Response('{}', 200);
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
                        for (final (index, key) in fetched.indexed)
                          {'id': 100 + index, 'streamType': 3, 'codec': 'srt', 'key': '/library/streams$key'},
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

  Future<SubtitleDownloader> pumpControls(WidgetTester tester) async {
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
              onPlaybackSourceChanged:
                  ({newMediaIndex, newPreset, newAudioStreamId, newSubtitleChoice, addedSubtitle}) async {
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
    for (var i = 0; i < 150 && !condition(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  bool shows(String text) => find.text(text).evaluate().isNotEmpty;

  testWidgets('fetches the file and turns it on, one tap being enough', (tester) async {
    final download = await pumpControls(tester);
    final found = Completer<PlexSubtitleSearchResult?>();

    // Tapped before the search was through, and again out of impatience.
    download(found.future, languageCode: 'de', id: 'de');
    download(found.future, languageCode: 'de', id: 'de');
    await tester.pump();
    expect(find.text('Untertitel wird geladen …'), findsOneWidget);
    expect(fetched, isEmpty);

    found.complete(result('/a'));
    await settle(tester, () => turnedOn.isNotEmpty);

    expect(fetched, ['/a']);
    expect(turnedOn, [100]);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('says so when there is none, and when the server fails', (tester) async {
    final download = await pumpControls(tester);

    download(Future.value(), languageCode: 'de', id: 'de');
    await settle(tester, () => shows(t.videoControls.noSubtitlesFound));
    expect(find.text(t.videoControls.noSubtitlesFound), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    await tester.pump(const Duration(seconds: 1));

    serverFails = true;
    download(Future.value(result('/a')), languageCode: 'de', id: 'de');
    await settle(tester, () => shows(t.videoControls.subtitleDownloadFailed));
    expect(find.text(t.videoControls.subtitleDownloadFailed), findsOneWidget);

    expect(turnedOn, isEmpty);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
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
