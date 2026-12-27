import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:plezy/exceptions/media_server_exceptions.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/focus/focusable_action_bar.dart';
import 'package:plezy/focus/input_mode_tracker.dart';
import 'package:plezy/i18n/strings.g.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/media/library_filter_result.dart';
import 'package:plezy/media/library_query.dart';
import 'package:plezy/media/media_backend.dart';
import 'package:plezy/media/media_hub.dart';
import 'package:plezy/media/media_item.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/media/media_library.dart';
import 'package:plezy/media/media_server_client.dart';
import 'package:plezy/media/media_sort.dart';
import 'package:plezy/media/server_capabilities.dart';
import 'package:plezy/mixins/refreshable.dart';
import 'package:plezy/mixins/tab_visibility_aware.dart';
import 'package:plezy/providers/discover_provider.dart';
import 'package:plezy/providers/download_provider.dart';
import 'package:plezy/providers/hidden_libraries_provider.dart';
import 'package:plezy/providers/libraries_provider.dart';
import 'package:plezy/providers/multi_server_provider.dart';
import 'package:plezy/screens/libraries/libraries_screen.dart';
import 'package:plezy/screens/collection_detail_screen.dart';
import 'package:plezy/screens/libraries/tabs/library_browse_tab.dart';
import 'package:plezy/screens/libraries/tabs/base_library_tab.dart';
import 'package:plezy/services/multi_server_manager.dart';
import 'package:plezy/services/library_events/library_event_service.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/services/storage_service.dart';
import 'package:plezy/theme/mono_theme.dart';
import 'package:plezy/utils/desktop_window_padding.dart';
import 'package:plezy/utils/media_server_http_client.dart';
import 'package:plezy/utils/library_content_notifier.dart';
import 'package:plezy/media/library_change_event.dart';
import 'package:plezy/widgets/backend_badge.dart';
import 'package:plezy/widgets/focusable_media_card.dart';
import 'package:plezy/widgets/focusable_tab_chip.dart';
import 'package:plezy/widgets/overlay_sheet.dart';
import 'package:plezy/utils/platform_detector.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:shared_preferences_platform_interface/types.dart';

import '../../test_helpers/download_fixtures.dart';
import '../../test_helpers/library_tab_scaffold.dart';
import '../../test_helpers/media_items.dart';
import '../../test_helpers/multi_server_fixtures.dart';
import '../../test_helpers/prefs.dart';
import '../../test_helpers/profile_navigation.dart';

const _libraryA = MediaLibrary(
  id: 'movies',
  backend: MediaBackend.plex,
  title: 'Library A',
  kind: MediaKind.movie,
  serverId: 'server',
);
const _libraryB = MediaLibrary(
  id: 'shows',
  backend: MediaBackend.plex,
  title: 'Library B',
  kind: MediaKind.show,
  serverId: 'server',
);
// Shared libraries show only Browse and Playlists, so switching to one
// rebuilds the tab set.
const _sharedLibrary = MediaLibrary(
  id: 'shared',
  backend: MediaBackend.plex,
  title: 'Shared',
  kind: MediaKind.movie,
  isShared: true,
  serverId: 'server',
);
// Mirrors the library_browse_tab_test harness: a Jellyfin music library whose
// server has a live fake client, so the browse tab loads real (fake) pages.
const _musicLibrary = MediaLibrary(
  id: 'music',
  backend: MediaBackend.jellyfin,
  title: 'Music',
  kind: MediaKind.artist,
  serverId: 'server-c',
);
// A movie library on the live fake server, so its Genres tab and the Browse
// tab it hands off to both load.
const _jellyfinMovies = MediaLibrary(
  id: 'jf-movies',
  backend: MediaBackend.jellyfin,
  title: 'Movies',
  kind: MediaKind.movie,
  serverId: 'server-c',
);
// A long name on a non-shared show library, so the phone toolbar carries
// Shuffle as well as Manage and Refresh — and Library options too once Browse
// is the saved tab. That is the four-action worst case of #3021.
const _longLibrary = MediaLibrary(
  id: 'anime',
  backend: MediaBackend.plex,
  title: 'Animés (KenzNath) Japanese Animation',
  kind: MediaKind.show,
  serverId: 'server',
  serverName: 'Living Room Media Server With A Long Name',
);
// A second server, so the picker title adds the server-name line.
const _otherServerLibrary = MediaLibrary(
  id: 'movies',
  backend: MediaBackend.jellyfin,
  title: 'Movies',
  kind: MediaKind.movie,
  serverId: 'server-b',
  serverName: 'Server B',
);
// Pixel 5, the #3021 report device.
const _phoneViewport = Size(393, 851);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    resetSharedPreferencesForTest();
    TvDetectionService.debugSetAppleTVOverride(false);
  });

  tearDown(() => TvDetectionService.debugSetAppleTVOverride(null));

  // Keep this test first: ContentChanges is a singleton whose reload timer
  // belongs to the test that creates it, so after another Browse test it never
  // fires and the assertions below would hold for the wrong reason.
  testWidgets('service removals evict Discover and Browse without bypassing their pacers', (tester) async {
    final client = _MoviesClient();
    final harness = await _Harness.create(
      _GatedPreferences({'selected_library_key': _libraryA.globalKey}),
      clients: [client],
      libraryOrder: const [_libraryA],
    );
    addTearDown(harness.dispose);
    final enabled = ValueNotifier(true);
    addTearDown(enabled.dispose);
    await harness.pump(tester, enabled: enabled);
    final discover = DiscoverProvider(
      harness.multiServer,
      harness.hiddenLibraries,
      harness.libraries,
      profileId: 'profile',
      isProfileBinding: () => false,
      syncSystemShelf: (_, _) async {},
    );
    addTearDown(discover.dispose);
    await discover.load();
    final service = LibraryEventService(harness.multiServer.serverManager)..sync();
    addTearDown(service.dispose);
    var pageRequests = client.pageRequestCount;
    final onDeckCalls = client.onDeckCalls;
    client.movies = [_movie('B'), _movie('C')];
    client.channel.emit(
      LibraryChangeEvent(
        serverId: ServerId('server'),
        libraryIds: const {'movies'},
        itemsRemoved: true,
        removedItemIds: const {'A'},
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('A'), findsNothing);
    expect(discover.onDeck.map((item) => item.id), ['B', 'C']);
    expect(client.pageRequestCount, pageRequests);
    expect(client.onDeckCalls, onDeckCalls);
    expect(find.text('B'), findsOneWidget, reason: 'surviving titles never enter the loading state');
    await tester.pump(const Duration(seconds: 4));
    // Custom fork: ContentChanges has the open page reload after a deletion.
    expect(client.pageRequestCount, pageRequests + 1, reason: 'one quiet reload, not one per event');
    pageRequests = client.pageRequestCount;
    expect(client.onDeckCalls, onDeckCalls);

    enabled.value = false;
    await tester.pump();
    client.channel.emit(
      LibraryChangeEvent(
        serverId: ServerId('server'),
        libraryIds: const {'movies'},
        itemsRemoved: true,
        removedItemIds: const {'B'},
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('B'), findsNothing);
    expect(discover.onDeck.map((item) => item.id), ['C']);
    expect(client.pageRequestCount, pageRequests);
    expect(client.onDeckCalls, onDeckCalls);
    client.movies = [_movie('C'), _movie('D')];
    await tester.pump(const Duration(minutes: 2, seconds: 1));
    await tester.pump();
    expect(client.pageRequestCount, pageRequests + 1, reason: 'only the reload after the deletion while hidden');
    expect(client.onDeckCalls, onDeckCalls + 1);
    enabled.value = true;
    await tester.pump();
    (tester.state(find.byType(LibrariesScreen)) as TabVisibilityAware).onTabShown();
    await tester.pumpAndSettle();
    expect(find.text('C'), findsOneWidget);
    expect(find.text('D'), findsOneWidget);
  });

  testWidgets('a sidebar selection at first mount survives initialization', (tester) async {
    final preferences = _GatedPreferences({'selected_library_key': _libraryA.globalKey});
    final harness = await _Harness.create(preferences);
    addTearDown(harness.dispose);
    // The requested library is hidden, so it can be neither the saved key nor
    // the topmost visible default — exactly the reported repro.
    await harness.hiddenLibraries.hideLibrary(_libraryB.globalKey);
    final selected = <String>[];

    // MainScreen._selectLibrary registers its loadLibraryByKey callback before
    // the frame that mounts this screen, so it runs ahead of the post-frame
    // callback initState registers during that very frame's build.
    await harness.pump(
      tester,
      onLibrarySelected: selected.add,
      onFirstPostFrame: () =>
          (tester.state(find.byType(LibrariesScreen)) as LibraryLoadable).loadLibraryByKey(_libraryB.globalKey),
    );

    // Initialization must not follow up with the default library.
    expect(selected, [_libraryB.globalKey]);
    // ...and the content on screen is the requested library's.
    final mountedTabs = tester
        .widgetList(find.byWidgetPredicate((widget) => widget is BaseLibraryTab))
        .cast<BaseLibraryTab>()
        .toList();
    expect(mountedTabs, isNotEmpty);
    expect(mountedTabs.map((tab) => tab.library.globalKey).toSet(), {_libraryB.globalKey});
  });

  testWidgets('libraries arriving after an empty first load select the default library', (tester) async {
    final harness = await _Harness.create(_GatedPreferences({}), libraryOrder: const []);
    addTearDown(harness.dispose);
    final selected = <String>[];

    await harness.pump(tester, onLibrarySelected: selected.add);
    expect(selected, isEmpty);

    // Nothing else selects a library once they load (the phone dropdown only
    // renders with a selection), so the screen must pick the default itself.
    await harness.libraries.updateLibraryOrder(const [_libraryA, _libraryB]);
    await tester.pumpAndSettle();

    expect(selected, [_libraryA.globalKey]);
    expect(find.byWidgetPredicate((widget) => widget is BaseLibraryTab), findsWidgets);
  });

  // A narrow phone keeps Refresh direct too: without libraries the ⋮ menu
  // would hold it alone.
  for (final viewport in const [Size(1280, 720), _phoneViewport]) {
    testWidgets('toolbar refresh reloads the library list while none is selected (${viewport.width.toInt()} dp)', (
      tester,
    ) async {
      final harness = await _Harness.create(_GatedPreferences({}), clients: [_MoviesClient()], libraryOrder: const []);
      addTearDown(harness.dispose);
      harness.libraries.initialize(harness.multiServer.aggregationService);
      final selected = <String>[];

      await harness.pump(tester, onLibrarySelected: selected.add, viewport: viewport);
      expect(find.text(t.libraries.noLibrariesFound), findsOneWidget);

      // No tabs exist to refetch, so the button must reload the list itself.
      await tester.tap(find.byTooltip(t.common.refresh));
      await tester.pumpAndSettle();

      expect(selected, [_libraryA.globalKey]);
    });
  }

  testWidgets('a stale library load cannot replace the current library', (tester) async {
    final preferences = _GatedPreferences({
      'selected_library_key': _libraryB.globalKey,
      'library_tab_${_libraryA.globalKey}': LibraryTabType.playlists.name,
      'library_tab_${_libraryB.globalKey}': LibraryTabType.browse.name,
    });
    final harness = await _Harness.create(preferences);
    addTearDown(harness.dispose);
    final selected = <String>[];

    await harness.pump(tester, onLibrarySelected: selected.add);
    _expectOnlyBrowse(tester, harness, _libraryB);

    preferences.blockNextSelectedLibraryWrite(_libraryA.globalKey);
    final loadable = tester.state(find.byType(LibrariesScreen)) as LibraryLoadable;
    loadable.loadLibraryByKey(_libraryA.globalKey);
    await preferences.blocked;

    loadable.loadLibraryByKey(_libraryB.globalKey);
    await tester.pumpAndSettle();
    expect(selected.last, _libraryB.globalKey);
    _expectOnlyBrowse(tester, harness, _libraryB);

    preferences.release();
    await tester.pumpAndSettle();
    expect(selected.last, _libraryB.globalKey);
    _expectOnlyBrowse(tester, harness, _libraryB);
    final storage = await StorageService.getInstance();
    expect(storage.getSelectedLibraryKey(), _libraryB.globalKey);
  });

  // Custom fork: Browse is the only view (libraryExtraTabsEnabled), so a tab
  // saved by a build that still had the others has nothing to restore.
  testWidgets('every library shows only Browse, whatever tab was saved', (tester) async {
    final preferences = _GatedPreferences({
      'selected_library_key': _libraryA.globalKey,
      'library_tab_${_libraryA.globalKey}': LibraryTabType.playlists.name,
      'library_tab_${_libraryB.globalKey}': LibraryTabType.recommended.name,
      'library_tab_${_sharedLibrary.globalKey}': LibraryTabType.playlists.name,
    });
    final harness = await _Harness.create(preferences, libraryOrder: const [_libraryA, _libraryB, _sharedLibrary]);
    addTearDown(harness.dispose);

    await harness.pump(tester);
    _expectOnlyBrowse(tester, harness, _libraryA);

    final loadable = tester.state(find.byType(LibrariesScreen)) as LibraryLoadable;
    for (final library in const [_libraryB, _sharedLibrary, _libraryA]) {
      loadable.loadLibraryByKey(library.globalKey);
      await tester.pumpAndSettle();
      _expectOnlyBrowse(tester, harness, library);
    }
  });

  testWidgets('disposal rejects a pending saved-tab continuation', (tester) async {
    final preferences = _GatedPreferences({
      'selected_library_key': _libraryB.globalKey,
      'library_tab_${_libraryA.globalKey}': LibraryTabType.playlists.name,
    });
    final harness = await _Harness.create(preferences);
    addTearDown(harness.dispose);

    await harness.pump(tester);
    preferences.blockNextSelectedLibraryWrite(_libraryA.globalKey);
    final loadable = tester.state(find.byType(LibrariesScreen)) as LibraryLoadable;
    loadable.loadLibraryByKey(_libraryA.globalKey);
    await preferences.blocked;

    await tester.pumpWidget(const SizedBox());
    preferences.release();
    await tester.pump();

    expect(tester.takeException(), isNull);
  });

  testWidgets('refresh() refetches the selected library tabs in place (#2043)', (tester) async {
    final client = _PagedClient('server-c');
    final preferences = _GatedPreferences({
      'selected_library_key': _musicLibrary.globalKey,
      'library_tab_${_musicLibrary.globalKey}': LibraryTabType.browse.name,
    });
    final harness = await _Harness.create(preferences, clients: [client], libraryOrder: const [_musicLibrary]);
    addTearDown(harness.dispose);
    final selected = <String>[];

    // Paged browse content never quiesces enough for pumpAndSettle.
    await harness.pump(tester, onLibrarySelected: selected.add, settle: false);
    await pumpRequestFrames(tester);
    final loadsBefore = client.pageRequestCount;
    expect(loadsBefore, greaterThan(0));
    final selectionsBefore = selected.length;

    (tester.state(find.byType(LibrariesScreen)) as Refreshable).refresh();
    await pumpRequestFrames(tester);

    // The stale-resume sweep must reach the server again. Re-running
    // initialization (the pre-#2043 refresh) re-selects the unchanged saved
    // library, which never reloads its tabs, and this count stays flat.
    expect(client.pageRequestCount, greaterThan(loadsBefore));
    // In place: no re-selection churn.
    expect(selected.length, selectionsBefore);
  });

  testWidgets('Browse keeps navigation and selection through pending, failed and successful live refreshes', (
    tester,
  ) async {
    final client = _MoviesClient();
    final harness = await _Harness.create(
      _GatedPreferences({'selected_library_key': _libraryA.globalKey}),
      clients: [client],
      libraryOrder: const [_libraryA],
    );
    addTearDown(harness.dispose);
    await harness.pump(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    _cardFor(tester, 'A').focusNode!.requestFocus();
    await tester.pumpAndSettle();

    for (final failure in [
      StateError('fetch failed'),
      MediaServerHttpException(type: MediaServerHttpErrorType.cancelled, message: 'cancelled'),
      null,
    ]) {
      final gate = Completer<List<MediaItem>>();
      client.nextMovies = gate.future;
      final loads = client.pageRequestCount;
      _pushMoviesAdded();
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(minutes: 2, seconds: 1));
      expect(client.pageRequestCount, greaterThan(loads), reason: 'the refresh is pending');

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(_focusedMovie(), 'B', reason: 'the grid stays navigable while the refresh is pending');
      final parked = FocusManager.instance.primaryFocus;
      if (failure == null) {
        gate.complete([_movie('New'), _movie('C'), _movie('A'), _movie('B')]);
      } else {
        gate.completeError(failure);
      }
      await tester.pumpAndSettle();
      expect(_focusedMovie(), 'B');
      expect(FocusManager.instance.primaryFocus, same(parked), reason: 'the screen must not reset focus');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(_focusedMovie(), 'A', reason: 'failed or reordered titles remain interactive');
    }

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(_focusedMovie(), 'C', reason: 'the successful refresh landed in the server order');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(tester.widget<CollectionDetailScreen>(find.byType(CollectionDetailScreen)).collection.id, 'C');
  });

  testWidgets('a live refresh landing under a hosted cover does not reclaim focus', (tester) async {
    final client = _MoviesClient();
    final harness = await _Harness.create(
      _GatedPreferences({'selected_library_key': _libraryA.globalKey}),
      clients: [client],
      libraryOrder: const [_libraryA],
    );
    addTearDown(harness.dispose);
    await harness.pump(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    _cardFor(tester, 'B').focusNode!.requestFocus();
    await tester.pumpAndSettle();
    final gate = Completer<List<MediaItem>>();
    client.nextMovies = gate.future;
    final loads = client.pageRequestCount;
    _pushMoviesAdded();
    await tester.pump(const Duration(seconds: 4));
    await tester.pump(const Duration(minutes: 2, seconds: 1));
    expect(client.pageRequestCount, greaterThan(loads), reason: 'the refresh is pending');
    final cover = FocusNode();
    addTearDown(cover.dispose);
    final controller = OverlaySheetController.of(tester.element(find.byType(LibrariesScreen)));
    unawaited(
      controller.show<void>(
        initialFocusNode: cover,
        builder: (_) => Focus(
          focusNode: cover,
          child: const SizedBox(height: 100, child: Text('Cover')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    gate.complete([_movie('New'), _movie('A'), _movie('B'), _movie('C')]);
    await tester.pumpAndSettle();
    expect(find.text('New'), findsOneWidget, reason: 'the refresh landed');
    expect(cover.hasPrimaryFocus, isTrue);
    controller.close();
    await tester.pumpAndSettle();
    expect(_focusedMovie(), 'B');
  });

  testWidgets('entering the screen while its tab loads focuses the content once it lands', (tester) async {
    final client = _MoviesClient();
    final harness = await _Harness.create(
      _GatedPreferences({'selected_library_key': _libraryA.globalKey}),
      clients: [client],
      libraryOrder: const [_libraryA],
    );
    addTearDown(harness.dispose);
    await harness.pump(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();

    final gate = Completer<List<MediaItem>>();
    client.nextMovies = gate.future;
    final screen = tester.state(find.byType(LibrariesScreen));
    (screen as Refreshable).refresh();
    await tester.pump();
    (screen as FocusableTab).focusActiveTabIfReady();
    // The loading tab renders a spinner, so it never settles.
    await tester.pump();
    await tester.pump();
    expect(_focusedMovie(), isNull, reason: 'nothing to focus yet');

    gate.complete([_movie('A'), _movie('B')]);
    await tester.pumpAndSettle();

    expect(_focusedMovie(), 'A', reason: 'focus must not stay outside the content');
  });

  testWidgets('a long library name ellipsizes before the phone toolbar actions (#3021)', (tester) async {
    final harness = await _Harness.create(
      _GatedPreferences({
        'selected_library_key': _longLibrary.globalKey,
        'library_tab_${_longLibrary.globalKey}': LibraryTabType.browse.name,
      }),
      libraryOrder: const [_longLibrary, _libraryA],
    );
    addTearDown(harness.dispose);

    await harness.pump(tester, viewport: _phoneViewport);
    _expectPickerClearsToolbar(tester, [_longLibrary.title]);

    // A larger system font still ellipsizes rather than overlapping.
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();
    _expectPickerClearsToolbar(tester, [_longLibrary.title]);
  });

  testWidgets('a long name on a multi-server setup ellipsizes the picker title and server label (#3021)', (
    tester,
  ) async {
    final harness = await _Harness.create(
      _GatedPreferences({
        'selected_library_key': _longLibrary.globalKey,
        'library_tab_${_longLibrary.globalKey}': LibraryTabType.browse.name,
      }),
      libraryOrder: const [_longLibrary, _otherServerLibrary],
    );
    addTearDown(harness.dispose);

    await harness.pump(tester, viewport: _phoneViewport);

    _expectPickerClearsToolbar(tester, [_longLibrary.title, _longLibrary.serverName!]);
    final badge = find.descendant(of: find.byTooltip(t.libraries.selectLibrary), matching: find.byType(BackendBadge));
    expect(badge, findsOneWidget);
    expect(
      tester.getRect(badge).right,
      lessThan(tester.getRect(find.byIcon(Symbols.arrow_drop_down_rounded)).left),
      reason: 'the server badge stays visible',
    );
  });

  testWidgets('a narrow phone keeps Library options and Shuffle direct and folds Manage and Refresh into a menu', (
    tester,
  ) async {
    final client = _PagedClient('server-c');
    final harness = await _Harness.create(
      _GatedPreferences({
        'selected_library_key': _jellyfinMovies.globalKey,
        'library_tab_${_jellyfinMovies.globalKey}': LibraryTabType.browse.name,
      }),
      clients: [client],
      libraryOrder: const [_jellyfinMovies],
    );
    addTearDown(harness.dispose);
    // Paged browse content never quiesces enough for pumpAndSettle.
    await harness.pump(tester, viewport: _phoneViewport, settle: false);
    await pumpRequestFrames(tester);

    expect(find.byTooltip(t.libraries.manageLibraries), findsNothing);
    expect(find.byTooltip(t.common.refresh), findsNothing);
    _expectActionOrder(tester, [t.libraries.libraryOptions, t.libraries.shuffleLibrary, t.common.options]);

    Future<void> openMenu() async {
      await tester.tap(find.byTooltip(t.common.options));
      await pumpRequestFrames(tester);
      expect(find.text(t.libraries.manageLibraries), findsOneWidget);
      expect(find.text(t.common.refresh), findsOneWidget);
    }

    // Dismissing the menu runs neither entry.
    final loads = client.pageRequestCount;
    await openMenu();
    await tester.tapAt(const Offset(8, 8));
    await pumpRequestFrames(tester);
    expect(find.text(t.common.refresh), findsNothing);
    expect(find.text(t.libraries.manageLibraries), findsNothing);
    expect(client.pageRequestCount, loads);

    // Refresh refetches the library's tabs in place, as the button did.
    await openMenu();
    await tester.tap(find.text(t.common.refresh));
    await pumpRequestFrames(tester);
    expect(client.pageRequestCount, greaterThan(loads));

    await openMenu();
    await tester.tap(find.text(t.libraries.manageLibraries));
    await pumpRequestFrames(tester);
    expect(find.text(t.common.refresh), findsNothing, reason: 'the menu closed');
    expect(find.text(t.libraries.manageLibraries), findsOneWidget, reason: 'the management sheet opened');
  });

  testWidgets('a 600 dp phone layout keeps every toolbar action direct', (tester) async {
    final harness = await _Harness.create(
      _GatedPreferences({
        'selected_library_key': _longLibrary.globalKey,
        'library_tab_${_longLibrary.globalKey}': LibraryTabType.browse.name,
      }),
      libraryOrder: const [_longLibrary, _libraryA],
    );
    addTearDown(harness.dispose);

    await harness.pump(tester, viewport: const Size(600, 960));

    expect(tester.takeException(), isNull);
    _expectActionOrder(tester, [
      t.libraries.manageLibraries,
      t.libraries.libraryOptions,
      t.libraries.shuffleLibrary,
      t.common.refresh,
    ]);
    expect(find.byTooltip(t.common.options), findsNothing);
  });

  testWidgets('TV keeps Manage, Shuffle and Refresh direct', (tester) async {
    TvDetectionService.debugSetAppleTVOverride(true);
    final harness = await _Harness.create(
      _GatedPreferences({
        'selected_library_key': _longLibrary.globalKey,
        'library_tab_${_longLibrary.globalKey}': LibraryTabType.browse.name,
      }),
      libraryOrder: const [_longLibrary, _libraryA],
    );
    addTearDown(harness.dispose);

    await harness.pump(tester, viewport: const Size(960, 540));

    expect(tester.takeException(), isNull);
    _expectActionOrder(tester, [t.libraries.manageLibraries, t.libraries.shuffleLibrary, t.common.refresh]);
    expect(find.byTooltip(t.libraries.libraryOptions), findsNothing);
    expect(find.byTooltip(t.common.options), findsNothing);
  });

  testWidgets('keyboard Select on the narrow toolbar menu focuses its first entry and Back returns to it', (
    tester,
  ) async {
    final harness = await _Harness.create(
      _GatedPreferences({
        'selected_library_key': _longLibrary.globalKey,
        'library_tab_${_longLibrary.globalKey}': LibraryTabType.browse.name,
      }),
      clients: [_MoviesClient()],
      libraryOrder: const [_longLibrary, _libraryA],
    );
    addTearDown(harness.dispose);
    await harness.pump(tester, viewport: _phoneViewport);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    _cardFor(tester, 'A').focusNode!.requestFocus();
    await tester.pumpAndSettle();

    // Custom fork: without a tab strip, Up from the first row enters the
    // actions directly; Right walks them to the ⋮.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(_focusedLabel(), 'libraries_browse_options');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(_focusedLabel(), 'libraries_shuffle');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(_focusedLabel(), 'libraries_more');

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text(t.common.refresh), findsOneWidget);
    expect(
      FocusManager.instance.primaryFocus!.rect.contains(tester.getCenter(find.text(t.libraries.manageLibraries))),
      isTrue,
      reason: 'the first entry has focus',
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text(t.common.refresh), findsNothing);
    expect(_focusedLabel(), 'libraries_more');

    // Crossing 600 dp swaps ⋮ for Manage and Refresh; the focused Shuffle
    // survives both ways.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(_focusedLabel(), 'libraries_shuffle');
    tester.view.physicalSize = const Size(800, 851);
    await tester.pumpAndSettle();
    expect(find.byTooltip(t.libraries.manageLibraries), findsOneWidget);
    expect(_focusedLabel(), 'libraries_shuffle');
    tester.view.physicalSize = _phoneViewport;
    await tester.pumpAndSettle();
    expect(find.byTooltip(t.libraries.manageLibraries), findsNothing);
    expect(_focusedLabel(), 'libraries_shuffle');
  });
}

String? _focusedLabel() => FocusManager.instance.primaryFocus?.debugLabel;

/// Asserts the screen shows [library]'s Browse view and nothing to switch away
/// from it: one tab, no tab chips.
void _expectOnlyBrowse(WidgetTester tester, _Harness harness, MediaLibrary library) {
  final controller = harness.controller(tester);
  expect(controller.length, 1);
  expect(controller.index, 0);
  expect(find.byType(FocusableTabChip), findsNothing);
  final tab = tester.widget<BaseLibraryTab>(find.byWidgetPredicate((widget) => widget is BaseLibraryTab));
  expect(tab, isA<LibraryBrowseTab>());
  expect(tab.library.globalKey, library.globalKey);
  expect(tab.isActive, isTrue);
}

/// Asserts each of [tooltips] names exactly one toolbar action, laid out left
/// to right in that order.
void _expectActionOrder(WidgetTester tester, List<String> tooltips) {
  final centers = [for (final tooltip in tooltips) tester.getCenter(find.byTooltip(tooltip)).dx];
  for (var i = 1; i < centers.length; i++) {
    expect(centers[i], greaterThan(centers[i - 1]), reason: '${tooltips[i]} follows ${tooltips[i - 1]}');
  }
}

/// Asserts the phone library picker shows each of [texts] on one ellipsized
/// line, and that the picker and its ▾ end before the toolbar actions start
/// instead of painting under them (#3021).
void _expectPickerClearsToolbar(WidgetTester tester, List<String> texts) {
  expect(tester.takeException(), isNull);
  final picker = find.byTooltip(t.libraries.selectLibrary);
  final arrow = tester.getRect(find.descendant(of: picker, matching: find.byIcon(Symbols.arrow_drop_down_rounded)));
  final actions = tester.getRect(
    find.ancestor(of: find.byTooltip(t.libraries.shuffleLibrary), matching: find.byType(FocusableActionBar)),
  );
  for (final text in texts) {
    final finder = find.descendant(of: picker, matching: find.text(text));
    expect(tester.renderObject<RenderParagraph>(finder).didExceedMaxLines, isTrue, reason: '"$text" is ellipsized');
    expect(tester.getRect(finder).right, lessThanOrEqualTo(arrow.left));
  }
  expect(arrow.right, lessThanOrEqualTo(actions.left));
}

final class _Harness {
  _Harness({required this.libraries, required this.hiddenLibraries, required this.multiServer});

  final LibrariesProvider libraries;
  final HiddenLibrariesProvider hiddenLibraries;
  final MultiServerProvider multiServer;

  static Future<_Harness> create(
    _GatedPreferences preferences, {
    List<MediaServerClient> clients = const [],
    List<MediaLibrary> libraryOrder = const [_libraryA, _libraryB],
  }) async {
    SharedPreferencesAsyncPlatform.instance = preferences;
    await SettingsService.getInstance();
    await StorageService.getInstance();
    final libraries = LibrariesProvider();
    await libraries.updateLibraryOrder(libraryOrder);
    final hiddenLibraries = HiddenLibrariesProvider();
    await hiddenLibraries.ensureInitialized();
    final manager = MultiServerManager();
    for (final client in clients) {
      manager.debugRegisterClientForTesting(client);
    }
    final multiServer = testMultiServerProvider(manager);
    return _Harness(libraries: libraries, hiddenLibraries: hiddenLibraries, multiServer: multiServer);
  }

  Future<void> pump(
    WidgetTester tester, {
    ValueChanged<String>? onLibrarySelected,
    bool settle = true,
    VoidCallback? onFirstPostFrame,
    ValueListenable<bool>? enabled,
    Size viewport = const Size(1280, 720),
  }) async {
    final downloads = NoSyncRulesDownloadProvider();
    addTearDown(downloads.dispose);
    tester.view.physicalSize = viewport;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    // Registered before the mounting frame, so it runs ahead of the callback
    // LibrariesScreen.initState adds during that frame's build.
    if (onFirstPostFrame != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => onFirstPostFrame());
    }

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<LibrariesProvider>.value(value: libraries),
          ChangeNotifierProvider<HiddenLibrariesProvider>.value(value: hiddenLibraries),
          ChangeNotifierProvider<MultiServerProvider>.value(value: multiServer),
          ChangeNotifierProvider<DownloadProvider>.value(value: downloads),
        ],
        child: InputModeTracker(
          child: MaterialApp(
            theme: monoTheme(MonoPalette.dark),
            builder: (_, child) => withProfileNavigationScope(child: child!),
            // Production never pads this app bar for macOS traffic lights: the
            // side-nav layouts sit under MainScreen's SideNavigationScope and the
            // phone layout runs only on iOS/Android. Without the scope a macOS
            // test host would reserve 80 px of title width no device does.
            home: SideNavigationScope(
              child: OverlaySheetHost(
                child: FocusScope(
                  child: enabled == null
                      ? LibrariesScreen(onLibrarySelected: onLibrarySelected)
                      : ValueListenableBuilder<bool>(
                          valueListenable: enabled,
                          child: LibrariesScreen(onLibrarySelected: onLibrarySelected),
                          builder: (_, value, child) => TickerMode(enabled: value, child: child!),
                        ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    if (settle) await tester.pumpAndSettle();
  }

  TabController controller(WidgetTester tester) {
    final dynamic state = tester.state(find.byType(LibrariesScreen));
    return state.tabController as TabController;
  }

  void dispose() {
    libraries.dispose();
    hiddenLibraries.dispose();
    multiServer.dispose();
  }
}

final class _GatedPreferences extends InMemorySharedPreferencesAsync {
  _GatedPreferences(super.data) : super.withData();

  String? _blockedValue;
  Completer<void>? _entered;
  Completer<void>? _release;

  Future<void> get blocked => _entered!.future;

  void blockNextSelectedLibraryWrite(String value) {
    _blockedValue = value;
    _entered = Completer<void>();
    _release = Completer<void>();
  }

  void release() {
    final release = _release;
    if (release != null && !release.isCompleted) release.complete();
  }

  @override
  Future<bool> setString(String key, String value, SharedPreferencesOptions options) async {
    final result = await super.setString(key, value, options);
    if (key.endsWith('selected_library_key') && value == _blockedValue) {
      _blockedValue = null;
      _entered!.complete();
      await _release!.future;
    }
    return result;
  }
}

/// Minimal paged client so the browse tab performs real loads; every other
/// client call (e.g. the recommended tab's hub fetch) throws via
/// [noSuchMethod] and lands in that tab's caught error state.
class _PagedClient implements MediaServerClient {
  _PagedClient(String serverId) : serverId = ServerId(serverId);

  @override
  final ServerId serverId;

  var pageRequestCount = 0;

  @override
  String get serverName => 'Server C';

  @override
  MediaBackend get backend => MediaBackend.jellyfin;

  @override
  ServerCapabilities get capabilities => ServerCapabilities.jellyfin;

  @override
  Future<List<MediaSort>> fetchSortOptions(String libraryId, {String? libraryType}) async => const [];

  @override
  Future<LibraryFilterResult> fetchLibraryFiltersWithValues(String libraryId, {MediaKind? libraryKind}) async {
    return LibraryFilterResult.empty;
  }

  @override
  Future<LibraryPage<MediaItem>> fetchLibraryPagedContent(
    String libraryId, {
    required LibraryQuery query,
    MediaKind? libraryKind,
    AbortController? abort,
  }) async {
    pageRequestCount++;
    return LibraryPage<MediaItem>(
      items: [
        testMediaItem(
          id: 'artist-$pageRequestCount',
          backend: MediaBackend.jellyfin,
          kind: MediaKind.artist,
          title: 'Artist',
          serverId: serverId.value,
          serverName: serverName,
        ),
      ],
      totalCount: 1,
    );
  }

  // Browse also reads the collections, to leave sub-collections out.
  @override
  Future<List<MediaLibrary>> fetchLibraries() async => const [_libraryA];

  @override
  Future<LibraryPage<MediaItem>> fetchCollectionsPage(
    String libraryId, {
    int? start,
    int? size,
    AbortController? abort,
  }) async => const LibraryPage(items: [], totalCount: 0);

  @override
  void close() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

FocusableMediaCard _cardFor(WidgetTester tester, String title) =>
    tester.widget<FocusableMediaCard>(find.ancestor(of: find.text(title), matching: find.byType(FocusableMediaCard)));

/// The title of the Browse card holding focus, if one does.
String? _focusedMovie() =>
    (FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<FocusableMediaCard>()?.item
            as MediaItem?)
        ?.title;

/// A server push that titles were added to the movie library.
void _pushMoviesAdded() => LibraryContentNotifier().notifyChanged(
  LibraryChangeEvent(serverId: ServerId('server'), libraryIds: const {'movies'}, itemsAdded: true),
);

// A collection mixed into the movie grid, so Select opens a cheap page.
MediaItem _movie(String title) =>
    testMediaItem(id: title, title: title, kind: MediaKind.collection, backend: MediaBackend.plex, serverId: 'server');

/// Plex movie library on a live push channel: [movies] fill both the Browse
/// grid and Continue Watching.
class _MoviesClient extends _PagedClient {
  _MoviesClient() : super('server');

  @override
  final Object authenticationSessionId = Object();

  @override
  MediaBackend get backend => MediaBackend.plex;

  @override
  ServerCapabilities get capabilities => ServerCapabilities.plex;

  List<MediaItem> movies = [_movie('A'), _movie('B'), _movie('C')];

  /// Answers the next page request instead of [movies].
  Future<List<MediaItem>>? nextMovies;
  int onDeckCalls = 0;
  final channel = _HubPushChannel();

  @override
  LibraryEventChannel createLibraryEventChannel() => channel;

  @override
  Future<LibraryPage<MediaItem>> fetchLibraryPagedContent(
    String libraryId, {
    required LibraryQuery query,
    MediaKind? libraryKind,
    AbortController? abort,
  }) async {
    pageRequestCount++;
    final pending = nextMovies;
    nextMovies = null;
    final items = pending == null ? List.of(movies) : await pending;
    return LibraryPage<MediaItem>(items: items, totalCount: items.length);
  }

  @override
  Future<MediaItem?> fetchItem(String id) async => _movie(id);

  @override
  Future<LibraryPage<MediaItem>> fetchCollectionPage(
    String collectionId, {
    int? start,
    int? size,
    AbortController? abort,
    String? libraryId,
    String? libraryTitle,
  }) async => const LibraryPage(items: [], totalCount: 0);

  @override
  Future<List<MediaHub>> fetchGlobalHubs({
    int limit = defaultHubPreviewLimit,
    bool includePlaybackHubs = true,
    HubFetchDiagnostics? diagnostics,
  }) async => const [];

  @override
  Future<List<MediaItem>> fetchContinueWatching({int? count = 20, Set<String> excludedLibraryIds = const {}}) async {
    onDeckCalls++;
    return List.of(movies);
  }
}

class _HubPushChannel implements LibraryEventChannel {
  final _events = StreamController<LibraryChangeEvent>.broadcast();

  @override
  Stream<LibraryChangeEvent> get events => _events.stream;

  void emit(LibraryChangeEvent event) => _events.add(event);

  @override
  void start() {}

  @override
  void stop() {}

  @override
  void dispose() => unawaited(_events.close());
}
