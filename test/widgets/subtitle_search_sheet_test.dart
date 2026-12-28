import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:plezy/database/app_database.dart';
import 'package:plezy/i18n/strings.g.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/providers/multi_server_provider.dart';
import 'package:plezy/services/plex_api_cache.dart';
import 'package:plezy/utils/platform_detector.dart';
import 'package:plezy/widgets/focusable_list_tile.dart';
import 'package:plezy/widgets/overlay_sheet.dart';
import 'package:plezy/widgets/video_controls/models/track_controls_state.dart';
import 'package:plezy/widgets/video_controls/sheets/subtitle_search_sheet.dart';
import 'package:provider/provider.dart';

import '../test_helpers/backend_client_fixtures.dart';
import '../test_helpers/multi_server_fixtures.dart';
import '../test_helpers/theme.dart';

void main() {
  group('resolveSubtitleSearchLanguageCode', () {
    String resolve(String? saved, String system) =>
        resolveSubtitleSearchLanguageCode(savedLanguageCode: saved, systemLocale: Locale(system));

    test('prefers saved language over system language', () {
      expect(resolve('en', 'de'), 'en');
      expect(resolve('de', 'en'), 'de');
    });

    test('normalizes saved locale or three-letter language', () {
      expect(resolve('de_AT', 'en'), 'de');
      expect(resolve('eng', 'de'), 'en');
    });

    test('falls back to system language when the saved one is not offered', () {
      expect(resolve('fr', 'de'), 'de');
      expect(resolve('zz', 'de'), 'de');
      expect(resolve(null, 'de'), 'de');
    });

    test('falls back to English when neither is offered', () {
      expect(resolve('fr', 'nl'), 'en');
      expect(resolve('zz', 'xx'), 'en');
    });
  });

  group('sheet geometry', () {
    setUp(() {
      LocaleSettings.setLocaleSync(AppLocale.en);
      // The 720 assertion below is the desktop-window ceiling, so pin both
      // gates it reads rather than inheriting the host OS.
      PlatformDetector.debugSetIsDesktopOSOverride(true);
      TvDetectionService.debugSetAppleTVOverride(false);
    });

    tearDown(() {
      PlatformDetector.debugSetIsDesktopOSOverride(null);
      TvDetectionService.debugSetAppleTVOverride(null);
    });

    testWidgets('search body keeps a stable height so the focused field cannot slide', (tester) async {
      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await _pumpSearchSheet(tester);

      // No MultiServerProvider, so the search resolves to no client and the
      // results area is empty. A shrink-wrapping body would collapse here.
      final emptyHeight = _sheetHeight(tester);
      expect(emptyHeight, 720, reason: 'search surface fills the windowed height ceiling');

      // Switching to the language picker must not move the geometry either.
      await tester.tap(find.text('English'));
      await tester.pumpAndSettle();
      expect(_sheetHeight(tester), emptyHeight);
    });

    testWidgets('only German and English can be picked', (tester) async {
      await _pumpSearchSheet(tester);
      await tester.tap(find.text('English'));
      await tester.pumpAndSettle();
      expect(find.byType(FocusableListTile), findsNWidgets(2));
      expect(find.byType(TextField), findsNothing);

      await tester.tap(find.text('German'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsOneWidget);
      expect(find.text('German'), findsOneWidget);
      expect(find.text('English'), findsNothing);
    });
  });

  group('search error contract', () {
    late AppDatabase database;

    setUp(() {
      LocaleSettings.setLocaleSync(AppLocale.en);
      database = AppDatabase.forTesting(NativeDatabase.memory());
      PlexApiCache.initialize(database);
    });

    tearDown(() => database.close());

    testWidgets('HTTP 500 from searchSubtitles shows the sheet error state, not "no subtitles found"', (tester) async {
      final client = testPlexClient(serverId: ServerId('server'), handler: (_) async => http.Response('{}', 500));
      final provider = testMultiServer(clients: [client]).provider;

      await _pumpSearchSheet(tester, multiServer: provider);

      // [PlexClient._wrapListApiCall] rethrows HTTP failures; the sheet's
      // catch must render its error text instead of an empty-result state,
      // and that text is the localized reason, never the raw exception.
      expect(find.text(t.errors.searchFailed(error: t.errors.reasonServerError)), findsOneWidget);
      expect(find.textContaining('HTTP 500'), findsNothing);
      expect(find.text(t.videoControls.noSubtitlesFound), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });

    testWidgets('a download that never appears says it may have failed, not that it downloaded', (tester) async {
      final client = testPlexClient(
        serverId: ServerId('server'),
        handler: (request) async => http.Response(
          request.method == 'GET'
              ? '{"MediaContainer":{"Stream":[{"id":1,"key":"/sub/1","title":"Film.2024.srt","displayTitle":"English"}]}}'
              : '{}',
          200,
          headers: {'content-type': 'application/json'},
        ),
      );
      final provider = testMultiServer(clients: [client]).provider;

      await _pumpSearchSheet(
        tester,
        multiServer: provider,
        onSubtitleDownloaded: ({required serverId, required ratingKey}) async => SubtitleDownloadApplyOutcome.timedOut,
      );
      await tester.tap(find.text('Film.2024.srt'));
      await tester.pumpAndSettle();

      expect(find.text(t.videoControls.subtitleDownloadTimedOut), findsOneWidget);
      expect(find.text(t.videoControls.subtitleDownloadedNotApplied), findsNothing);
    });
  });
}

/// Height of the sheet box the host lays out, i.e. what the user sees.
double _sheetHeight(WidgetTester tester) {
  return tester.getSize(find.descendant(of: find.byType(OverlaySheetHost), matching: find.byType(AnimatedSize))).height;
}

Future<void> _pumpSearchSheet(
  WidgetTester tester, {
  MultiServerProvider? multiServer,
  Future<SubtitleDownloadApplyOutcome> Function({required String serverId, required String ratingKey})?
  onSubtitleDownloaded,
}) async {
  final app = MaterialApp(
    theme: ThemeData(extensions: const [testMonoTokens]),
    home: OverlaySheetHost(
      child: Builder(
        builder: (context) => Scaffold(
          body: ElevatedButton(
            onPressed: () => OverlaySheetController.of(context).show<void>(
              builder: (_) =>
                  SubtitleSearchSheet(ratingKey: '1', serverId: 'server', onSubtitleDownloaded: onSubtitleDownloaded),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    ),
  );
  await tester.pumpWidget(
    multiServer == null ? app : ChangeNotifierProvider<MultiServerProvider>.value(value: multiServer, child: app),
  );
  await tester.tap(find.text('Open'));
  await tester.pumpAndSettle();
}
