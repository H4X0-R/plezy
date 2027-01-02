import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:material_symbols_icons/symbols.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/focus/focusable_button.dart';
import 'package:plezy/focus/input_mode_tracker.dart';
import 'package:plezy/i18n/strings.g.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/models/plex/plex_home_user.dart';
import 'package:plezy/profiles/profile.dart';
import 'package:plezy/providers/multi_server_provider.dart';
import 'package:plezy/services/multi_server_manager.dart';
import 'package:plezy/services/plex_api_cache.dart';
import 'package:plezy/services/plex_auth_service.dart';
import 'package:plezy/services/start_times.dart';
import 'package:plezy/theme/mono_theme.dart';
import 'package:plezy/widgets/server_activities_button.dart';
import 'package:provider/provider.dart';

import '../test_helpers/backend_client_fixtures.dart';
import '../test_helpers/multi_server_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase database;

  setUp(() {
    LocaleSettings.setLocaleSync(AppLocale.en);
    database = AppDatabase.forTesting(NativeDatabase.memory());
    PlexApiCache.initialize(database);
  });

  tearDown(() => database.close());

  group('the button is for the owner and admins of the server', () {
    MultiServerProvider servers({required bool owned, bool online = true}) {
      final manager = MultiServerManager()
        ..debugRegisterClientForTesting(
          testPlexClient(serverId: ServerId('plex-server'), handler: (_) async => http.Response('{}', 200)),
          online: online,
          plexServer: PlexServer(
            name: 'Plex',
            clientIdentifier: 'plex-server',
            accessToken: 'token',
            connections: const [],
            owned: owned,
          ),
        );
      final provider = testMultiServerProvider(manager);
      addTearDown(() {
        provider.dispose();
        manager.dispose();
      });
      return provider;
    }

    Profile member({required bool admin}) => Profile.virtualPlexHome(
      connectionId: 'plex-1',
      homeUser: PlexHomeUser(
        id: 1,
        uuid: 'member',
        title: 'Member',
        username: null,
        email: null,
        friendlyName: null,
        thumb: '',
        updatedAt: null,
        hasPassword: false,
        restricted: !admin,
        admin: admin,
        guest: false,
        protected: false,
      ),
    );

    test('with an admin profile, and for the owner without one', () {
      expect(ServerActivitiesButton.isFor(servers(owned: true), member(admin: true)), isTrue);
      expect(ServerActivitiesButton.isFor(servers(owned: false), member(admin: true)), isTrue);
      expect(ServerActivitiesButton.isFor(servers(owned: true), null), isTrue);
    });

    test('not with another profile, on a shared server or without one', () {
      expect(ServerActivitiesButton.isFor(servers(owned: true), member(admin: false)), isFalse);
      expect(ServerActivitiesButton.isFor(servers(owned: false), null), isFalse);
      expect(ServerActivitiesButton.isFor(servers(owned: true, online: false), member(admin: true)), isFalse);
    });
  });

  testWidgets('togglePanel opens and closes the server activities overlay', (tester) async {
    final multiServerProvider = testMultiServer().provider;
    final buttonKey = GlobalKey<ServerActivitiesButtonState>();

    await tester.pumpWidget(
      TranslationProvider(
        child: ChangeNotifierProvider<MultiServerProvider>.value(
          value: multiServerProvider,
          child: MaterialApp(
            home: Scaffold(body: ServerActivitiesButton(key: buttonKey)),
          ),
        ),
      ),
    );

    buttonKey.currentState!.togglePanel();
    await tester.pump();
    await tester.pump();

    expect(find.text(t.serverTasks.title), findsOneWidget);
    expect(find.text(t.serverTasks.noTasks), findsOneWidget);

    buttonKey.currentState!.togglePanel();
    await tester.pump();

    expect(find.text(t.serverTasks.title), findsNothing);
  });

  testWidgets('polls three seconds after completion without overlapping activity aggregates', (tester) async {
    final transport = _ControlledActivitiesClient();
    final harness = await _pumpActivitiesHarness(tester, transport);

    expect(transport.activityRequests, hasLength(1));
    transport.completeActivities(0, const ['Initial activity']);
    await tester.pump();
    await tester.pump();
    expect(find.text('Initial activity'), findsOneWidget);

    await tester.pump(const Duration(seconds: 3));
    expect(transport.activityRequests, hasLength(2));
    expect(transport.activeActivityGets, 1);

    await tester.pump(const Duration(seconds: 4));
    expect(transport.activityRequests, hasLength(2));
    expect(transport.maximumActiveActivityGets, 1);

    transport.completeActivities(1, const ['Completed poll']);
    await tester.pump();
    await tester.pump();
    expect(find.text('Completed poll'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 2999));
    expect(transport.activityRequests, hasLength(2));
    await tester.pump(const Duration(milliseconds: 1));
    expect(transport.activityRequests, hasLength(3));
    expect(transport.maximumActiveActivityGets, 1);

    harness.buttonKey.currentState!.togglePanel();
    await tester.pump();
  });

  testWidgets('close and reopen rejects a stale completion and preserves the new poll cadence', (tester) async {
    final transport = _ControlledActivitiesClient(honorAbort: false);
    final harness = await _pumpActivitiesHarness(tester, transport);
    final oldRequest = transport.activityRequests.single;

    harness.buttonKey.currentState!.togglePanel();
    await tester.pump();
    await expectLater(oldRequest.abortObserved.future, completes);

    harness.buttonKey.currentState!.togglePanel();
    await tester.pump();
    expect(transport.activityRequests, hasLength(2));

    transport.completeActivities(1, const ['Fresh activity']);
    await tester.pump();
    await tester.pump();
    expect(find.text('Fresh activity'), findsOneWidget);

    transport.completeActivities(0, const ['Old activity']);
    await tester.pump();
    await tester.pump();
    expect(find.text('Fresh activity'), findsOneWidget);
    expect(find.text('Old activity'), findsNothing);

    await tester.pump(const Duration(milliseconds: 2999));
    expect(transport.activityRequests, hasLength(2));
    await tester.pump(const Duration(milliseconds: 1));
    expect(transport.activityRequests, hasLength(3));
    transport.completeActivities(2, const ['Next activity']);
    await tester.pump();
    await tester.pump();

    harness.buttonKey.currentState!.togglePanel();
    await tester.pump();
  });

  testWidgets('post-cancel refresh cannot be undone by a pre-cancel poll', (tester) async {
    final transport = _ControlledActivitiesClient(honorAbort: false);
    final harness = await _pumpActivitiesHarness(tester, transport);

    transport.completeActivities(0, const ['Cancelable activity'], cancellable: true);
    await tester.pump();
    await tester.pump();
    expect(find.text('Cancelable activity'), findsOneWidget);

    await tester.pump(const Duration(seconds: 3));
    expect(transport.activityRequests, hasLength(2));

    await tester.tap(find.byTooltip(t.common.cancel));
    await tester.pump();
    await tester.pump();
    expect(transport.deleteCount, 1);
    expect(transport.activityRequests, hasLength(3));
    await expectLater(transport.activityRequests[1].abortObserved.future, completes);

    transport.completeActivities(2, const []);
    await tester.pump();
    await tester.pump();
    expect(find.text(t.serverTasks.noTasks), findsOneWidget);

    transport.completeActivities(1, const ['Cancelable activity'], cancellable: true);
    await tester.pump();
    await tester.pump();
    expect(find.text(t.serverTasks.noTasks), findsOneWidget);
    expect(find.text('Cancelable activity'), findsNothing);
    expect(transport.activityRequests, hasLength(3));

    harness.buttonKey.currentState!.togglePanel();
    await tester.pump();
  });

  testWidgets('arrow keys reach the cancel button, which shows focus and cancels on select', (tester) async {
    final transport = _ControlledActivitiesClient(honorAbort: false);
    await _pumpActivitiesHarness(tester, transport, trackInputMode: true);

    transport.completeActivities(0, const ['Cancelable activity'], cancellable: true);
    await tester.pump();
    await tester.pump();

    // Arrow enters keyboard mode and hands focus from the panel scope to the
    // first cancel button.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();

    final cancel = find.byTooltip(t.common.cancel);
    expect(find.ancestor(of: cancel, matching: find.byType(FocusableButton)), findsOneWidget);
    expect(Focus.of(tester.element(cancel)).hasPrimaryFocus, isTrue);
    expect(InputModeTracker.isKeyboardMode(tester.element(cancel)), isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pump();
    await tester.pump();

    expect(transport.deleteCount, 1);
    expect(transport.activityRequests, hasLength(2), reason: 'a cancel triggers an immediate refresh');
    transport.completeActivities(1, const []);
    await tester.pump();
    await tester.pump();
    expect(find.text(t.serverTasks.noTasks), findsOneWidget);

    // Back still closes the panel once focus has moved into it.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.text(t.serverTasks.title), findsNothing);
  });

  testWidgets('general tasks lead and every row keeps an equally long line', (tester) async {
    final transport = _ControlledActivitiesClient();
    final harness = await _pumpActivitiesHarness(tester, transport);
    transport.completeRaw(0, [
      {'uuid': 'a', 'title': 'Scanning', 'subtitle': 'Shows', 'progress': -1, 'cancellable': false},
      {'uuid': 'b', 'title': 'Scheduled tasks', 'subtitle': '', 'progress': 0, 'cancellable': true},
      {'uuid': 'c', 'title': 'Generating thumbnails ' * 6, 'subtitle': 'Episode ' * 20, 'progress': 42},
    ]);
    await tester.pump();
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(tester.getTopLeft(find.text('Scheduled tasks')).dy, lessThan(tester.getTopLeft(find.text('Scanning')).dy));
    final lines = find.byType(LinearProgressIndicator);
    expect(tester.widgetList<LinearProgressIndicator>(lines).map((line) => line.value), [0, 0, 0.42]);
    expect({for (var i = 0; i < 3; i++) tester.getSize(lines.at(i)).width}, hasLength(1));

    harness.buttonKey.currentState!.togglePanel();
    await tester.pump();
  });

  testWidgets('what is being played stands above the tasks', (tester) async {
    final transport = _ControlledActivitiesClient()
      ..sessions = [
        {
          'sessionKey': '7',
          'type': 'episode',
          'ratingKey': '4711',
          'title': 'Pilot',
          'grandparentTitle': 'Some Show',
          'parentIndex': 2,
          'index': 1,
          'viewOffset': 600000,
          'duration': 2400000,
          'User': {'title': 'Tom'},
          'Player': {'title': 'Wohnzimmer', 'state': 'playing', 'machineIdentifier': 'tv-1', 'local': true},
          'Session': {'location': 'lan'},
          'Media': [
            {
              'Part': [
                {
                  'Stream': [
                    {'streamType': 1, 'selected': true},
                    {'streamType': 2, 'selected': '1', 'languageCode': 'deu', 'language': 'Deutsch'},
                    {'streamType': 2, 'languageCode': 'fra'},
                    {'streamType': 3, 'selected': true, 'languageTag': 'en-US'},
                  ],
                },
              ],
            },
          ],
        },
        {
          'sessionKey': '8',
          'type': 'movie',
          'title': 'Some Film',
          'year': 2024,
          'viewOffset': '1000',
          'Player': {'product': 'Plex Web', 'state': 'paused', 'local': false},
          'Session': {'location': 'wan'},
          'Media': [
            {'id': 1},
            {
              'selected': true,
              'Part': [
                {
                  'Stream': [
                    {'streamType': 2, 'languageCode': 'jpn'},
                    {'streamType': 3, 'languageCode': 'deu'},
                  ],
                },
              ],
            },
          ],
          'TranscodeSession': {'videoDecision': 'transcode'},
        },
        {'sessionKey': '9'},
      ];
    StartTimes.note(StartTimes.keyFor('tv-1', '4711')!, const Duration(milliseconds: 485));
    addTearDown(StartTimes.reset);
    final harness = await _pumpActivitiesHarness(tester, transport);
    transport.completeActivities(0, const ['Scanning']);
    await tester.pump();
    await tester.pump();

    expect(find.text('3'), findsOneWidget);
    for (final text in [
      'Some Show',
      'S2E1',
      'German · English',
      'Tom · Wohnzimmer',
      t.fileInfo.directPlay,
      '0.5 s · 10:00 / 40:00',
    ]) {
      expect(find.text(text), findsOneWidget, reason: text);
    }
    for (final text in ['Some Film', 'Japanese', 'Plex Web', '${t.fileInfo.transcoding} (Remote)']) {
      expect(find.text(text), findsOneWidget, reason: text);
    }
    expect(find.byIcon(Symbols.pause_rounded), findsOneWidget);
    final bars = tester.widgetList<LinearProgressIndicator>(find.byType(LinearProgressIndicator));
    expect(bars.map((bar) => bar.value), [0.25, 0, 0.5]);
    expect(tester.getTopLeft(find.text('Some Film')).dy, lessThan(tester.getTopLeft(find.text('Scanning')).dy));

    harness.buttonKey.currentState!.togglePanel();
    await tester.pump();
  });

  testWidgets('tasks still show when the server refuses to tell what is played', (tester) async {
    final transport = _ControlledActivitiesClient()..sessionStatus = 403;
    final harness = await _pumpActivitiesHarness(tester, transport);
    transport.completeActivities(0, const ['Scanning']);
    await tester.pump();
    await tester.pump();
    expect(find.text('Scanning'), findsOneWidget);
    expect(find.text('1'), findsOneWidget);
    harness.buttonKey.currentState!.togglePanel();
    await tester.pump();
  });
}

class _ActivitiesHarness {
  const _ActivitiesHarness(this.buttonKey);

  final GlobalKey<ServerActivitiesButtonState> buttonKey;
}

Future<_ActivitiesHarness> _pumpActivitiesHarness(
  WidgetTester tester,
  _ControlledActivitiesClient transport, {
  bool trackInputMode = false,
}) async {
  final serverId = ServerId('plex-server');
  final client = testPlexClient(serverId: serverId, serverName: 'Test server', httpClient: transport);
  final multiServerProvider = testMultiServer(clients: [client]).provider;
  final buttonKey = GlobalKey<ServerActivitiesButtonState>();

  Widget app = MaterialApp(
    theme: monoTheme(MonoPalette.dark),
    home: Scaffold(body: ServerActivitiesButton(key: buttonKey)),
  );
  if (trackInputMode) app = InputModeTracker(child: app);

  await tester.pumpWidget(
    TranslationProvider(
      child: ChangeNotifierProvider<MultiServerProvider>.value(value: multiServerProvider, child: app),
    ),
  );
  buttonKey.currentState!.togglePanel();
  await tester.pump();
  return _ActivitiesHarness(buttonKey);
}

class _ControlledActivityRequest {
  _ControlledActivityRequest(this.request);

  final http.BaseRequest request;
  final response = Completer<http.StreamedResponse>();
  final abortObserved = Completer<void>();
}

class _ControlledActivitiesClient extends http.BaseClient {
  _ControlledActivitiesClient({this.honorAbort = true});

  final bool honorAbort;
  final activityRequests = <_ControlledActivityRequest>[];
  var activeActivityGets = 0;
  var maximumActiveActivityGets = 0;
  var deleteCount = 0;
  List<Map<String, dynamic>> sessions = const [];
  var sessionStatus = 200;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (request.method == 'DELETE' && request.url.path.startsWith('/activities/')) {
      deleteCount++;
      return Future.value(_response(request, const {}));
    }
    if (request.url.path == '/status/sessions') {
      return Future.value(
        _response(request, {
          'MediaContainer': {'Metadata': sessions},
        }, status: sessionStatus),
      );
    }
    if (request.method != 'GET' || request.url.path != '/activities') {
      return Future.value(_response(request, const {}));
    }

    final pending = _ControlledActivityRequest(request);
    activityRequests.add(pending);
    activeActivityGets++;
    if (activeActivityGets > maximumActiveActivityGets) {
      maximumActiveActivityGets = activeActivityGets;
    }

    final abortTrigger = (request as http.Abortable).abortTrigger!;
    unawaited(
      abortTrigger.then((_) {
        if (!pending.abortObserved.isCompleted) {
          pending.abortObserved.complete();
        }
        if (honorAbort && !pending.response.isCompleted) {
          pending.response.completeError(http.RequestAbortedException(request.url));
        }
      }),
    );

    return pending.response.future.whenComplete(() {
      activeActivityGets--;
    });
  }

  void completeRaw(int requestIndex, List<Map<String, dynamic>> activities) {
    final pending = activityRequests[requestIndex];
    pending.response.complete(
      _response(pending.request, {
        'MediaContainer': {'Activity': activities},
      }),
    );
  }

  void completeActivities(int requestIndex, List<String> titles, {bool cancellable = false}) {
    final pending = activityRequests[requestIndex];
    if (pending.response.isCompleted) return;
    pending.response.complete(
      _response(pending.request, {
        'MediaContainer': {
          'Activity': [
            for (var index = 0; index < titles.length; index++)
              {
                'uuid': 'activity-$requestIndex-$index',
                'type': 'library.update',
                'title': titles[index],
                'progress': 50,
                'cancellable': cancellable,
              },
          ],
        },
      }),
    );
  }

  http.StreamedResponse _response(http.BaseRequest request, Map<String, dynamic> body, {int status = 200}) {
    return http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(body))),
      status,
      headers: const {'content-type': 'application/json'},
      request: request,
    );
  }
}
