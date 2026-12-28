import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:plezy/i18n/strings.g.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/media/media_item.dart';
import 'package:plezy/mpv/mpv.dart';
import 'package:plezy/services/jellyfin_mappers.dart';
import 'package:plezy/services/playback_start_trace.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/watch_together/providers/watch_together_provider.dart';
import 'package:plezy/widgets/video_controls/widgets/video_controls_header.dart';
import 'package:provider/provider.dart';

import '../test_helpers/player_streams.dart';
import '../test_helpers/prefs.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    LocaleSettings.setLocaleSync(AppLocale.en);
    await initializeDateFormatting('en');
  });

  testWidgets('title-less mapped movie builds with localized fallback in both layouts', (tester) async {
    final item = _mappedItem({'Id': 'movie-without-name', 'Type': 'Movie'});

    for (final style in VideoHeaderStyle.values) {
      await _pumpHeader(tester, metadata: item, style: style);

      expect(find.text(t.common.unknown), findsOneWidget, reason: style.name);
      expect(tester.takeException(), isNull, reason: style.name);
    }
  });

  testWidgets('title-less mapped episode keeps series identity and uses fallback in both layouts', (tester) async {
    final item = _mappedItem({
      'Id': 'episode-without-name',
      'Type': 'Episode',
      'SeriesName': 'Mapped Series',
      'ParentIndexNumber': 2,
      'IndexNumber': 3,
    });

    for (final style in VideoHeaderStyle.values) {
      await _pumpHeader(tester, metadata: item, style: style);

      final expectedEpisodeLine = switch (style) {
        VideoHeaderStyle.singleLine => 'Mapped Series · S2E3 · ${t.common.unknown}',
        VideoHeaderStyle.multiLine => 'S2 E3 · ${t.common.unknown}',
      };
      expect(find.text(expectedEpisodeLine), findsOneWidget, reason: style.name);
      expect(tester.takeException(), isNull, reason: style.name);
    }
  });

  testWidgets('ordinary mapped episode wording remains unchanged in both layouts', (tester) async {
    final item = _mappedItem({
      'Id': 'titled-episode',
      'Type': 'Episode',
      'Name': 'The Arrival',
      'SeriesName': 'Mapped Series',
      'ParentIndexNumber': 1,
      'IndexNumber': 4,
    });

    for (final style in VideoHeaderStyle.values) {
      await _pumpHeader(tester, metadata: item, style: style);

      final expectedEpisodeLine = switch (style) {
        VideoHeaderStyle.singleLine => 'Mapped Series · S1E4 · The Arrival',
        VideoHeaderStyle.multiLine => 'S1 E4 · The Arrival',
      };
      expect(find.text(expectedEpisodeLine), findsOneWidget, reason: style.name);
      expect(find.text(t.common.unknown), findsNothing, reason: style.name);
    }
  });

  testWidgets('the time a start took stands before the clock, only while starts are measured', (tester) async {
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    final settings = await SettingsService.getInstance();
    final item = _mappedItem({'Id': 'movie', 'Type': 'Movie', 'Name': 'Film'});
    final started = find.textContaining(RegExp(r'^\d+ ms · $'));
    final trace = PlaybackStartTrace.instance;

    trace.begin('Start');
    trace.finish();
    await _pumpHeader(tester, metadata: item, style: .multiLine);
    expect(started, findsNothing);

    await settings.write(SettingsService.measureStartTimes, true);
    trace.begin('Start');
    await tester.pump(const Duration(milliseconds: 1));
    expect(started, findsNothing);

    trace.finish();
    await tester.pump(const Duration(milliseconds: 1));
    expect(started, findsOneWidget);

    trace.begin('Start');
    trace.fail();
    await tester.pump(const Duration(milliseconds: 1));
    expect(started, findsNothing);

    await tester.pump(const Duration(seconds: 3));
  });

  // Custom fork: it used to stand at the bottom.
  testWidgets('the length is followed by when it will be over, given a player', (tester) async {
    final item = _mappedItem({
      'Id': 'episode',
      'Type': 'Episode',
      'Name': 'The Arrival',
      'SeriesName': 'Mapped Series',
      'ParentIndexNumber': 1,
      'IndexNumber': 4,
      'RunTimeTicks': const Duration(minutes: 43).inMicroseconds * 10,
    });

    await _pumpHeader(tester, metadata: item, style: .multiLine);
    expect(find.text('S1 E4 · The Arrival · 43min'), findsOneWidget);

    await _pumpHeader(tester, metadata: item, style: .multiLine, player: _Player());
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is Text &&
            RegExp(r'^S1 E4 · The Arrival · 43min \(endet \d{1,2}:\d{2}(.[AP]M)?\)$').hasMatch(widget.data ?? ''),
      ),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox());

    await tester.runAsync(() => LocaleSettings.setLocale(AppLocale.de));
    addTearDown(() => LocaleSettings.setLocaleSync(AppLocale.en));
    await _pumpHeader(tester, metadata: item, style: .multiLine);
    expect(find.text('S1 E4 · The Arrival · 43 min'), findsOneWidget);
  });
}

class _Player implements Player {
  @override
  final PlayerState state = const PlayerState(playing: true, duration: Duration(minutes: 43));

  @override
  final PlayerStreams streams = emptyPlayerStreams();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

MediaItem _mappedItem(Map<String, dynamic> json) {
  return JellyfinMappers.mediaItem(
    json,
    serverId: ServerId('header-test-server'),
    serverName: 'Test Server',
    absolutizer: null,
  )!;
}

Future<void> _pumpHeader(
  WidgetTester tester, {
  required MediaItem metadata,
  required VideoHeaderStyle style,
  Player? player,
}) async {
  final watchTogether = WatchTogetherProvider();
  addTearDown(watchTogether.dispose);

  await tester.pumpWidget(
    TranslationProvider(
      child: ChangeNotifierProvider<WatchTogetherProvider>.value(
        value: watchTogether,
        child: MaterialApp(
          home: Scaffold(
            backgroundColor: Colors.black,
            body: SizedBox(
              width: 900,
              child: VideoControlsHeader(metadata: metadata, style: style, onBack: () {}, player: player),
            ),
          ),
        ),
      ),
    ),
  );
}
