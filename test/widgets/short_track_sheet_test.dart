import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:material_symbols_icons/symbols.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/focus/input_mode_tracker.dart';
import 'package:plezy/i18n/strings.g.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/models/plex/plex_subtitle_search_result.dart';
import 'package:plezy/mpv/mpv.dart';
import 'package:plezy/providers/multi_server_provider.dart';
import 'package:plezy/services/plex_api_cache.dart';
import 'package:plezy/widgets/overlay_sheet.dart';
import 'package:plezy/widgets/video_controls/models/track_controls_state.dart';
import 'package:plezy/widgets/video_controls/sheets/short_track_sheet.dart';
import 'package:plezy/widgets/video_controls/sheets/subtitle_search_sheet.dart';
import 'package:plezy/widgets/video_controls/sheets/track_sheet.dart';
import 'package:provider/provider.dart';

import '../test_helpers/backend_client_fixtures.dart';
import '../test_helpers/multi_server_fixtures.dart';
import '../test_helpers/player_streams.dart';
import '../test_helpers/theme.dart';

const _audio = [
  AudioTrack(id: '1', language: 'ger', title: 'Deutsch AC3 5.1', codec: 'ac3'),
  AudioTrack(id: '2', language: 'eng', title: 'English TrueHD 7.1', codec: 'truehd'),
  AudioTrack(id: '3', language: 'eng', title: 'Commentary', codec: 'aac'),
];
const _french = AudioTrack(id: '8', language: 'fre', title: 'French');
const _unknown = AudioTrack(id: '9', title: 'Unbekannte Spur');
const _inside = [
  SubtitleTrack(id: '4', language: 'ger', title: 'Deutsch erzwungen', isForced: true),
  SubtitleTrack(id: '5', language: 'eng', title: 'English PGS'),
];
const _secondInside = SubtitleTrack(id: '8', language: 'eng', title: 'English SDH');
const _downloaded = SubtitleTrack(id: '6', language: 'ger', title: 'Film.srt', isExternal: true);
const _downloadedLater = SubtitleTrack(id: '7', language: 'ger', title: 'Later.srt', isExternal: true);

void main() {
  late AppDatabase database;
  late List<String> searched;

  /// What the internet has, by language.
  late Map<String, List<Map<String, Object?>>> online;
  var item = 0;

  setUpAll(() => LocaleSettings.setLocale(AppLocale.de));
  tearDownAll(() => LocaleSettings.setLocaleSync(AppLocale.en));

  setUp(() {
    database = AppDatabase.forTesting(NativeDatabase.memory());
    PlexApiCache.initialize(database);
    searched = [];
    online = {
      'de': [
        {'id': 1, 'key': '/de/1', 'score': 1.0},
        {'id': 2, 'key': '/de/2', 'score': 5.0},
      ],
      'en': [
        {'id': 3, 'key': '/en/1'},
      ],
    };
    // What was found is remembered for each title.
    item++;
  });
  tearDown(() => database.close());

  MultiServerProvider server() => testMultiServer(
    clients: [
      testPlexClient(
        serverId: ServerId('server'),
        handler: (request) async {
          final language = request.url.queryParameters['language']!;
          searched.add(language);
          return http.Response(
            jsonEncode({
              'MediaContainer': {'Stream': online[language] ?? const <Object>[]},
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        },
      ),
    ],
  ).provider;

  TrackControlsState state({SubtitleDownloader? onDownload, bool searches = true}) => TrackControlsState(
    ratingKey: 'item$item',
    serverId: 'server',
    subtitleSearchSupported: searches,
    onDownloadSubtitle: onDownload ?? (_, {required languageCode, required id}) {},
  );

  Future<_Player> open(
    WidgetTester tester, {
    TrackControlsState? controls,
    List<SubtitleTrack> subtitles = _inside,
    SubtitleTrack subtitle = SubtitleTrack.off,
    AudioTrack? audio,
    List<AudioTrack> audios = _audio,
    bool remote = false,
  }) async {
    final player = _Player(
      PlayerState(
        tracks: Tracks(audio: audios, subtitle: subtitles),
        track: TrackSelection(audio: audio ?? _audio.first, subtitle: subtitle),
      ),
    );
    await tester.pumpWidget(
      ChangeNotifierProvider<MultiServerProvider>.value(
        value: server(),
        child: InputModeTracker(
          child: MaterialApp(
            theme: ThemeData(extensions: const [testMonoTokens]),
            home: OverlaySheetHost(
              child: Scaffold(
                body: Builder(
                  builder: (context) => TextButton(
                    onPressed: () => unawaited(
                      OverlaySheetController.of(context).show<void>(
                        builder: (_) => ShortTrackSheet(player: player, trackControlsState: controls ?? state()),
                      ),
                    ),
                    autofocus: true,
                    child: const Text('open'),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    if (remote) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    } else {
      await tester.tap(find.text('open'));
    }
    await tester.pumpAndSettle();
    return player;
  }

  List<String> column(WidgetTester tester, {required bool right}) {
    final middle = tester.getCenter(find.byType(ShortTrackSheet)).dx;
    final tiles = find.descendant(of: find.byType(ShortTrackSheet), matching: find.byType(ListTile));
    return [
      for (final tile in tiles.evaluate())
        if ((tester.getCenter(find.byWidget(tile.widget)).dx > middle) == right)
          ((tile.widget as ListTile).title! as Text).data!,
    ];
  }

  bool isOn(WidgetTester tester) => tester.widget<Switch>(find.byType(Switch)).value;

  Finder tick(String label) => find.descendant(
    of: find.ancestor(of: find.text(label), matching: find.byType(ListTile)),
    matching: find.byIcon(Symbols.check_rounded),
  );

  testWidgets('shows languages only, with the rest behind the buttons', (tester) async {
    await open(tester);

    expect(column(tester, right: false), ['Deutsch', 'Englisch', 'Weitere']);
    expect(column(tester, right: true), ['Untertitel', 'Deutsch', 'Englisch', 'Untertitel suchen']);
    expect(tester.getSize(find.byType(ShortTrackSheet)).width, 440);
    // Both buttons on one line at the very bottom, though the left list is shorter.
    final bottom = tester.getRect(find.byType(ShortTrackSheet)).bottom;
    for (final label in ['Weitere', 'Untertitel suchen']) {
      final button = find.ancestor(of: find.text(label), matching: find.byType(ListTile));
      expect(tester.getRect(button).bottom, bottom, reason: label);
    }
    expect(isOn(tester), isFalse);
    expect(searched, ['de'], reason: 'English is in the file, German only for the foreign parts');
    // The languages stand level with those on the left.
    expect(tester.getCenter(find.text('Deutsch').first).dy, tester.getCenter(find.text('Deutsch').last).dy);
  });

  testWidgets('a sound track is picked with one tap and the menu is gone', (tester) async {
    final player = await open(tester);

    await tester.tap(find.text('Englisch').first);
    await tester.pumpAndSettle();

    expect(player.pickedAudio, ['2']);
    expect(find.byType(ShortTrackSheet), findsNothing);
  });

  testWidgets('sound in other languages is behind "Weitere"', (tester) async {
    await open(tester, audios: [_french, ..._audio], audio: _french);

    expect(column(tester, right: false), ['Deutsch', 'Englisch', 'Weitere']);
    expect(tick('Weitere'), findsOneWidget);
  });

  testWidgets('sound in other languages is offered where there is nothing else', (tester) async {
    await open(tester, audios: [_french, _unknown], audio: _french);

    expect(column(tester, right: false), ['Französisch', 'Unbekannte Spur']);
  });

  testWidgets('a subtitle language fetches the best from the internet and the menu is gone', (tester) async {
    final wanted = <(PlexSubtitleSearchResult?, String)>[];
    final player = await open(
      tester,
      controls: state(onDownload: (picked, {required languageCode, required id}) => wanted.add((picked, languageCode))),
    );

    await tester.tap(find.text('Deutsch').last);
    await tester.pumpAndSettle();

    expect(find.byType(ShortTrackSheet), findsNothing);
    expect(wanted, [(null, 'de')], reason: 'null stands for the best there is');
    expect(player.pickedSubtitles, isEmpty);
  });

  testWidgets('one fetched before is used again, without a search', (tester) async {
    final player = await open(tester, subtitles: [..._inside, _downloaded]);
    expect(column(tester, right: true), ['Untertitel', 'Deutsch', 'Englisch', 'Untertitel suchen']);
    expect(searched, isEmpty);

    await tester.tap(find.text('Deutsch').last);
    await tester.pumpAndSettle();

    expect(player.pickedSubtitles, ['6']);
    expect(find.byType(ShortTrackSheet), findsNothing);
  });

  testWidgets('one from the file goes before all others, other languages are left out', (tester) async {
    final wanted = <String>[];
    final player = await open(
      tester,
      controls: state(onDownload: (_, {required languageCode, required id}) => wanted.add(id)),
      subtitles: [
        const SubtitleTrack(id: '9', language: 'eng', title: 'Film.en.srt', isExternal: true),
        ..._inside,
        for (final (index, code) in ['fre', 'spa', 'ita', 'pol'].indexed)
          SubtitleTrack(id: '${20 + index}', language: code),
      ],
    );
    expect(column(tester, right: true), ['Untertitel', 'Deutsch', 'Englisch', 'Untertitel suchen']);

    await tester.tap(find.text('Englisch').last);
    await tester.pumpAndSettle();
    expect(player.pickedSubtitles, ['5']);
    expect(wanted, isEmpty);
  });

  testWidgets('the switch turns them off, and the same one on again', (tester) async {
    var player = await open(tester, subtitles: [..._inside, _downloaded], subtitle: _inside.last);
    expect(isOn(tester), isTrue);

    await tester.tap(find.text('Untertitel'));
    await tester.pumpAndSettle();
    expect(player.pickedSubtitles, [SubtitleTrack.off.id]);
    expect(find.byType(ShortTrackSheet), findsNothing);

    player = await open(tester, subtitles: [..._inside, _downloaded]);
    await tester.tap(find.text('Untertitel'));
    await tester.pumpAndSettle();
    expect(player.pickedSubtitles, [_inside.last.id]);
  });

  testWidgets('the switch turns on the first language there is', (tester) async {
    final player = await open(tester, subtitles: [..._inside, _downloaded]);
    await tester.tap(find.text('Untertitel'));
    await tester.pumpAndSettle();
    expect(player.pickedSubtitles, [_downloaded.id]);

    online = {'en': online['en']!};
    item++;
    final wanted = <String>[];
    Future<void> openForced() => open(
      tester,
      controls: state(onDownload: (_, {required languageCode, required id}) => wanted.add(id)),
      subtitles: [_inside.first],
    );
    await openForced();
    await tester.tap(find.text('Untertitel'));
    await tester.pumpAndSettle();
    expect(wanted, ['en']);

    online = {};
    item++;
    await openForced();
    await tester.tap(find.text('Untertitel'));
    await tester.pumpAndSettle();
    expect(wanted, ['en']);
    expect(find.byType(ShortTrackSheet), findsOneWidget);
  });

  testWidgets('says so where the internet has none', (tester) async {
    online = {'de': online['de']!};
    var asked = 0;
    await open(
      tester,
      controls: state(onDownload: (_, {required languageCode, required id}) => asked++),
      subtitles: [_inside.first],
    );

    expect(find.text('Keine gefunden'), findsOneWidget);
    await tester.tap(find.text('Englisch').last);
    await tester.pumpAndSettle();
    expect(asked, 0);
    expect(find.byType(ShortTrackSheet), findsOneWidget);
  });

  testWidgets('"Weitere" lists every sound track', (tester) async {
    final player = await open(tester);

    await tester.tap(find.text('Weitere'));
    await tester.pumpAndSettle();
    expect(find.byType(TrackSheet), findsOneWidget);
    expect(find.text(t.videoControls.subtitlesLabel), findsNothing);

    await tester.tap(find.textContaining('Commentary'));
    await tester.pumpAndSettle();
    expect(player.pickedAudio, ['3']);
    expect(find.byType(TrackSheet), findsNothing);
  });

  testWidgets('the search page has the subtitles of the file, by language', (tester) async {
    final player = await open(tester, subtitles: [..._inside, _secondInside, _downloaded, _downloadedLater]);

    await tester.tap(find.text('Untertitel suchen'));
    await tester.pumpAndSettle();
    // The language searched for is that of the system, English here.
    expect(find.text('Aus der Datei'), findsOneWidget);
    expect(find.text('Schon geladen'), findsNothing);
    expect(find.text('Aus dem Internet'), findsOneWidget);
    expect(find.textContaining('SDH'), findsOneWidget);
    expect(find.textContaining('PGS'), findsNothing, reason: 'stands for English in the menu already');
    expect(find.textContaining('erzwungen'), findsNothing);

    await tester.tap(find.text('Englisch').first);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, 'Deutsch'));
    await tester.pumpAndSettle();
    expect(find.textContaining('erzwungen'), findsOneWidget);
    expect(find.textContaining('SDH'), findsNothing);
    // The later one stands for German in the menu already.
    expect(find.text('Schon geladen'), findsOneWidget);
    expect(find.textContaining('Film.srt'), findsOneWidget);
    expect(find.textContaining('Later.srt'), findsNothing);

    await tester.tap(find.textContaining('erzwungen'));
    await tester.pumpAndSettle();
    expect(player.pickedSubtitles, ['4']);
    expect(find.byType(SubtitleSearchSheet), findsNothing);
  });

  testWidgets('a button is ticked while something behind it plays', (tester) async {
    await open(tester, audio: _audio.last, subtitle: _inside.first);

    expect(tick('Weitere'), findsOneWidget);
    expect(tick('Untertitel suchen'), findsOneWidget);
    expect(isOn(tester), isTrue);
  });

  testWidgets('without a search the subtitles of the file stand for their languages', (tester) async {
    final player = await open(tester, controls: state(searches: false));

    expect(column(tester, right: true), ['Untertitel', 'Englisch', 'Weitere']);
    expect(searched, isEmpty);
    await tester.tap(find.text('Englisch').last);
    await tester.pumpAndSettle();
    expect(player.pickedSubtitles, ['5']);
  });

  testWidgets('in the search page, too, a pick closes the menu at once', (tester) async {
    final wanted = <PlexSubtitleSearchResult?>[];
    online = {
      for (final language in ['de', 'en'])
        language: [
          {'id': 9, 'key': '/found', 'title': 'Found.srt'},
        ],
    };
    await open(
      tester,
      controls: state(onDownload: (result, {required languageCode, required id}) => wanted.add(result)),
    );

    await tester.tap(find.text('Untertitel suchen'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Found.srt'));
    await tester.pumpAndSettle();

    expect(find.byType(SubtitleSearchSheet), findsNothing);
    expect(find.byType(ShortTrackSheet), findsNothing);
    expect(wanted.single?.key, '/found');
  });

  testWidgets('a remote reaches every row and the other column', (tester) async {
    await open(tester, remote: true);
    String focused() {
      final focus = find.byElementPredicate((element) => element == FocusManager.instance.primaryFocus?.context);
      final label = find.descendant(of: focus, matching: find.byType(Text));
      return (label.evaluate().single.widget as Text).data!;
    }

    Future<void> press(LogicalKeyboardKey key) async {
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
    }

    final seen = <String>[focused()];
    for (var i = 0; i < 2; i++) {
      await press(LogicalKeyboardKey.arrowDown);
      seen.add(focused());
    }
    expect(seen, ['Deutsch', 'Englisch', 'Weitere']);

    await press(LogicalKeyboardKey.arrowRight);
    seen.clear();
    for (var i = 0; i < 4; i++) {
      await press(LogicalKeyboardKey.arrowUp);
    }
    for (var i = 0; i < 4; i++) {
      seen.add(focused());
      await press(LogicalKeyboardKey.arrowDown);
    }
    expect(seen, ['Untertitel', 'Deutsch', 'Englisch', 'Untertitel suchen']);
  });
}

class _Player implements Player {
  _Player(this.state);

  @override
  final PlayerState state;

  @override
  final PlayerStreams streams = emptyPlayerStreams();

  final pickedAudio = <String>[];
  final pickedSubtitles = <String>[];

  @override
  bool get supportsSecondarySubtitles => false;

  @override
  Future<void> selectAudioTrack(AudioTrack track) async => pickedAudio.add(track.id);

  @override
  Future<void> selectSubtitleTrack(SubtitleTrack track) async => pickedSubtitles.add(track.id);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
