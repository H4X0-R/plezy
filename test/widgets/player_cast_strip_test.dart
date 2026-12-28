import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:plezy/database/app_database.dart';
import 'package:plezy/focus/input_mode_tracker.dart';
import 'package:plezy/i18n/strings.g.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/media/media_role.dart';
import 'package:plezy/media/media_source_info.dart';
import 'package:plezy/mpv/mpv.dart';
import 'package:plezy/providers/playback_state_provider.dart';
import 'package:plezy/services/playback_cast.dart';
import 'package:plezy/services/plex_api_cache.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/widgets/video_controls/widgets/content_strip.dart';
import 'package:provider/provider.dart';

import '../test_helpers/backend_client_fixtures.dart';
import '../test_helpers/media_items.dart';
import '../test_helpers/prefs.dart';
import '../test_helpers/theme.dart';

/// Custom fork: the cast as the first page below the timeline.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const cast = [
    MediaRole(tag: 'Katherine McNamara', role: 'Clary Fray'),
    MediaRole(tag: 'Dominic Sherwood', role: 'Jace Wayland'),
  ];
  final chapters = [MediaChapter(id: 1, startTimeOffset: 10000, title: 'Chapter One')];
  late PlaybackStateProvider playback;

  setUp(() async {
    LocaleSettings.setLocaleSync(AppLocale.en);
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    await SettingsService.getInstance();
    playback = PlaybackStateProvider();
  });

  tearDown(() => playback.dispose());

  Widget harness(Widget child) => ChangeNotifierProvider<PlaybackStateProvider>.value(
    value: playback,
    child: InputModeTracker(
      child: MaterialApp(
        theme: ThemeData(extensions: const [testMonoTokens]),
        home: Scaffold(body: SizedBox(width: 600, height: 400, child: child)),
      ),
    ),
  );

  testWidgets('the cast comes first, chapters are one tap away', (tester) async {
    await tester.pumpWidget(
      harness(ContentStrip(player: _FakePlayer(), chapters: chapters, cast: cast, canControl: true)),
    );
    await tester.pump();
    expect(find.text('Katherine McNamara'), findsOneWidget);
    expect(find.text('Clary Fray'), findsOneWidget);
    expect(find.text('Chapter One'), findsNothing);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text(t.videoControls.chapters));
    await tester.pump();
    expect(find.text('Chapter One'), findsOneWidget);
    expect(find.text('Katherine McNamara'), findsNothing);
  });

  testWidgets('a cast that arrives later takes the page unless another was chosen', (tester) async {
    final player = _FakePlayer();
    Widget strip(List<MediaRole> people) =>
        harness(ContentStrip(player: player, chapters: chapters, cast: people, canControl: true));

    await tester.pumpWidget(strip(const []));
    await tester.pump();
    expect(find.text('Chapter One'), findsOneWidget);

    await tester.pumpWidget(strip(cast));
    await tester.pump();
    expect(find.text('Katherine McNamara'), findsOneWidget);

    await tester.tap(find.text(t.videoControls.chapters));
    await tester.pumpWidget(strip(const []));
    await tester.pumpWidget(strip(cast));
    await tester.pump();
    expect(find.text('Chapter One'), findsOneWidget);
  });

  testWidgets('Enter on a person stays in the strip instead of skipping the intro', (tester) async {
    final key = GlobalKey<ContentStripState>();
    final passedOn = <LogicalKeyboardKey>[];
    await tester.pumpWidget(
      harness(
        Focus(
          onKeyEvent: (_, event) {
            if (event is KeyDownEvent) passedOn.add(event.logicalKey);
            return KeyEventResult.ignored;
          },
          child: ContentStrip(
            key: key,
            player: _FakePlayer(),
            chapters: chapters,
            cast: cast,
            canControl: true,
            useFocusNavigation: true,
          ),
        ),
      ),
    );
    await tester.pump();
    key.currentState!.requestInitialFocus();
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'CastFocus0');

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyM);
    expect(passedOn, [LogicalKeyboardKey.keyM]);
  });

  testWidgets('with the remote: right to the next person, down to the chapters, up and out', (tester) async {
    final key = GlobalKey<ContentStripState>();
    var left = 0;
    await tester.pumpWidget(
      harness(
        ContentStrip(
          key: key,
          player: _FakePlayer(),
          chapters: chapters,
          cast: cast,
          canControl: true,
          useFocusNavigation: true,
          onNavigateUp: () => left++,
        ),
      ),
    );
    await tester.pump();
    key.currentState!.requestInitialFocus();
    await tester.pump();
    expect(find.text(t.discover.cast), findsOneWidget);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'CastFocus0');

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'CastFocus1');

    // Nothing to select on a person, and nothing breaks.
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(find.text('Chapter One'), findsOneWidget);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'ChapterFocus0');

    // The last page keeps the focus.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'ChapterFocus0');

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'CastFocus0');
    expect(left, 0);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(left, 1);
    expect(tester.takeException(), isNull);
  });

  test('guests of the episode first, then the rest of the show, nobody twice', () {
    final merged = mergeCast(
      const [MediaRole(tag: 'Guest', role: 'Victim'), MediaRole(tag: 'Katherine McNamara')],
      const [
        MediaRole(tag: 'katherine mcnamara ', role: 'Clary Fray', thumbPath: '/k.jpg'),
        MediaRole(tag: 'Dominic Sherwood', role: 'Jace Wayland'),
        MediaRole(tag: ' '),
      ],
    );
    expect([for (final person in merged) person.tag], ['Guest', 'Katherine McNamara', 'Dominic Sherwood']);
    expect(merged[1].role, 'Clary Fray');
    expect(merged[1].thumbPath, '/k.jpg');
  });

  group('cast of the show in one season', () {
    MediaRole person(String name) => MediaRole(tag: name);
    List<MediaRole> people(List<String> names) => [for (final name in names) person(name)];
    List<String> names(List<MediaRole> cast) => [for (final person in cast) person.tag];
    final show = people(['Left After One', 'Lead', 'Second Lead', 'Now And Then', 'Comes Later']);

    test('leaves out who is in other seasons only', () {
      final cast = showCastInSeason(show, [
        people(['Lead', 'second lead ', 'Guest A']),
        people(['Lead', 'Now And Then', 'Guest B']),
        people(['Lead', 'Second Lead']),
        people(['Lead', 'Second Lead', 'Guest C']),
      ]);
      expect(names(cast), ['Lead', 'Second Lead', 'Now And Then']);
    });

    test('stays whole when episodes name their guests alone', () {
      expect(
        showCastInSeason(show, [
          people(['Guest A', 'Now And Then']),
          people(['Guest B']),
          people([]),
          people(['Guest C']),
        ]),
        show,
      );
      expect(showCastInSeason(show, const []), show);
    });
  });

  testWidgets('an episode asks its season who is in it', (tester) async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    PlexApiCache.initialize(database);
    addTearDown(database.close);
    Map<String, Object> row(String id, List<String> cast) => {
      'ratingKey': id,
      'type': 'episode',
      'title': id,
      'Role': [
        for (final name in cast) {'tag': name},
      ],
    };
    final rows = {
      'show': row('show', ['Left After One', 'Lead', 'Second Lead']),
      'e1': row('e1', ['Lead', 'Second Lead', 'Guest A']),
      'e2': row('e2', ['Guest B', 'Lead']),
    };
    final client = testPlexClient(
      handler: (request) async {
        final path = request.url.pathSegments.skip(2).toList();
        final ids = path.last == 'children' ? ['e1', 'e2'] : path.first.split(',');
        return http.Response(
          jsonEncode({
            'MediaContainer': {
              'totalSize': ids.length,
              'Metadata': [for (final id in ids) rows[id]],
            },
          }),
          200,
          headers: const {'content-type': 'application/json'},
        );
      },
    );
    final episode = testMediaItem(
      id: 'e2',
      kind: MediaKind.episode,
      parentId: 'season',
      grandparentId: 'show',
      serverId: 'server-1',
    );
    final cast = (await tester.runAsync(() => loadPlaybackCast(episode, client)))!;
    expect([for (final person in cast) person.tag], ['Guest B', 'Lead', 'Second Lead']);
  });
}

class _FakePlayer implements Player {
  final List<Duration> seeks = [];

  @override
  PlayerState get state => PlayerState(duration: const Duration(minutes: 30));

  @override
  PlayerStreams get streams => const PlayerStreams(
    playing: Stream<bool>.empty(),
    completed: Stream<bool>.empty(),
    buffering: Stream<bool>.empty(),
    position: Stream<Duration>.empty(),
    duration: Stream<Duration>.empty(),
    seekable: Stream<bool>.empty(),
    buffer: Stream<Duration>.empty(),
    volume: Stream<double>.empty(),
    rate: Stream<double>.empty(),
    tracks: Stream<Tracks>.empty(),
    track: Stream<TrackSelection>.empty(),
    log: Stream<PlayerLog>.empty(),
    error: Stream<PlayerError>.empty(),
    audioDevice: Stream<AudioDevice>.empty(),
    audioDevices: Stream<List<AudioDevice>>.empty(),
    bufferRanges: Stream<List<BufferRange>>.empty(),
    playbackRestart: Stream<void>.empty(),
    backendSwitched: Stream<void>.empty(),
  );

  @override
  Future<void> seek(Duration position) async {
    seeks.add(position);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
