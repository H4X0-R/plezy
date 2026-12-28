import 'dart:async';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:openwatchparty/openwatchparty.dart' as owp;
import 'package:os_media_controls/os_media_controls.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/media/media_backend.dart';
import 'package:plezy/media/media_server_client.dart';
import 'package:plezy/media/server_capabilities.dart';
import 'package:plezy/models/transcode_quality_preset.dart';
import 'package:plezy/mpv/mpv.dart';
import 'package:plezy/providers/account_preferences_controller.dart';
import 'package:plezy/providers/companion_remote_provider.dart';
import 'package:plezy/providers/multi_server_provider.dart';
import 'package:plezy/providers/playback_state_provider.dart';
import 'package:plezy/screens/video_player_screen.dart';
import 'package:plezy/services/download_storage_service.dart';
import 'package:plezy/services/offline_watch_sync_service.dart';
import 'package:plezy/services/playback_coordinator.dart';
import 'package:plezy/services/playback_initialization_types.dart';
import 'package:plezy/services/playback_start_trace.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/services/tv_screen_watch.dart';
import 'package:plezy/utils/external_ids.dart';
import 'package:plezy/utils/platform_detector.dart';
import 'package:plezy/watch_together/providers/watch_together_provider.dart';
import 'package:provider/provider.dart';

import '../../test_helpers/fake_owp_relay.dart';
import '../../test_helpers/io_fakes.dart';
import '../../test_helpers/media_items.dart';
import '../../test_helpers/mock_player_channels.dart';
import '../../test_helpers/multi_server_fixtures.dart';
import '../../test_helpers/playback_report_fakes.dart';
import '../../test_helpers/prefs.dart';
import '../../test_helpers/tv_screen.dart';
import '../../test_helpers/watch_together_fakes.dart';

/// Custom fork: with the TV off nobody watches, so the video waits.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late PathProviderPlatform previousPathProvider;
  late AppDatabase db;

  setUpAll(initializeDateFormatting);

  setUp(() async {
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    DownloadStorageService.resetForTesting();
    await SettingsService.getInstance();
    root = await Directory.systemTemp.createTemp('tv_gone_test_');
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = FakePathProvider(root);
    await DownloadStorageService.instance.initialize(SettingsService.instance);
    db = AppDatabase.forTesting(NativeDatabase.memory());
    TvDetectionService.debugSetAppleTVOverride(true);
  });

  tearDown(() async {
    TvDetectionService.debugSetAppleTVOverride(null);
    TvScreenWatch.instance.debugReset();
    await db.close();
    DownloadStorageService.resetForTesting();
    SettingsService.resetForTesting();
    PathProviderPlatform.instance = previousPathProvider;
    await root.delete(recursive: true);
  });

  /// Runs [body] with a video that plays on a TV.
  Future<void> playing(
    WidgetTester tester,
    Future<void> Function(VideoPlayerScreenState state, _Player player) body, {
    WatchTogetherProvider? watchTogether,
    MediaServerClient? client,
  }) async {
    final multi = testMultiServer(clients: [client ?? _Client()]);
    final offlineWatch = OfflineWatchSyncService(database: db, serverManager: multi.manager);
    final accountPreferences = AccountPreferencesController();
    final initializationHold = Completer<void>();
    Future<void> holdInitialization() => initializationHold.future;
    PlaybackCoordinator.instance.registerMusicSession(stopAndDispose: holdInitialization);
    final player = _Player();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      PlaybackCoordinator.instance.unregisterMusicSession(holdInitialization);
      initializationHold.complete();
      await tester.pump();
      offlineWatch.dispose();
      accountPreferences.dispose();
      await player.dispose();
    });

    await withMockPlayerChannels(
      methodChannelName: 'com.plezy/mpv_player',
      eventChannelName: 'com.plezy/mpv_player/events',
      testBody: () async {
        final key = GlobalKey<VideoPlayerScreenState>();
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider(create: (_) => PlaybackStateProvider()),
              ChangeNotifierProvider<MultiServerProvider>.value(value: multi.provider),
              ChangeNotifierProvider<OfflineWatchSyncService>.value(value: offlineWatch),
              ChangeNotifierProvider<AccountPreferencesController>.value(value: accountPreferences),
              ChangeNotifierProvider<WatchTogetherProvider>.value(value: watchTogether ?? WatchTogetherProvider()),
              ChangeNotifierProvider(create: (_) => CompanionRemoteProvider()),
              Provider<AppDatabase>.value(value: db),
            ],
            child: MaterialApp(
              home: VideoPlayerScreen(
                key: key,
                metadata: testMediaItem(id: 'film', serverId: 'srv-1', backend: MediaBackend.jellyfin),
                selectedQualityPreset: TranscodeQualityPreset.original,
              ),
            ),
          ),
        );
        final state = key.currentState!;
        state.player = player;
        tellTvScreen('plug', plugged: true);
        await state.debugWirePlayerStreamsForTesting();
        if (watchTogether != null) state.debugBindWatchTogetherForTesting();
        player.emitPlaybackRestart();
        await state.debugMarkPlaybackStartedForTesting();
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        await body(state, player);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  }

  Future<void> leave(WidgetTester tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> comeBack(WidgetTester tester, bool Function() until) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    for (var i = 0; i < 400 && !until(); i++) {
      await tester.pump(const Duration(milliseconds: 50));
      if (!until()) await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 2)));
    }
    await tester.pump(const Duration(seconds: 1));
  }

  testWidgets('pauses three seconds after the TV is gone, and waits for Play', (tester) async {
    await playing(tester, (state, player) async {
      tellTvScreen('plug', plugged: false);
      await tester.pump(const Duration(milliseconds: 2900));
      expect(player.state.playing, isTrue);
      await tester.pump(const Duration(milliseconds: 200));
      expect(player.state.playing, isFalse);

      await tester.pump(const Duration(minutes: 20));
      tellTvScreen('plug', plugged: true);
      await tester.pump(const Duration(seconds: 2));
      expect(player.state.playing, isFalse);
      expect(state.chromeController.controlsVisible, isTrue, reason: 'Play is one press away');

      await player.play();
      await tester.pump(const Duration(seconds: 10));
      expect(player.state.playing, isTrue);
    });
  });

  testWidgets('plays through a change of the picture format', (tester) async {
    await playing(tester, (state, player) async {
      final commands = player.commandLog.length;
      tellTvScreen('plug', plugged: false);
      await tester.pump(const Duration(seconds: 2));
      tellTvScreen('plug', plugged: true);
      await tester.pump(const Duration(seconds: 10));
      expect(player.commandLog.skip(commands), isEmpty);
      expect(player.state.playing, isTrue);

      // One that takes its time is made up for.
      tellTvScreen('plug', plugged: false);
      await tester.pump(const Duration(seconds: 6));
      expect(player.state.playing, isFalse);
      tellTvScreen('plug', plugged: true);
      await tester.pump(const Duration(milliseconds: 100));
      expect(player.state.playing, isTrue);
    });
  });

  testWidgets('a paused video stays paused when the TV comes back at once', (tester) async {
    await playing(tester, (state, player) async {
      state.debugMediaControlRouterForTesting().route(const PauseEvent());
      await tester.pump(const Duration(milliseconds: 100));
      expect(player.state.playing, isFalse);
      tellTvScreen('plug', plugged: false);
      await tester.pump(const Duration(seconds: 5));
      tellTvScreen('plug', plugged: true);
      await tester.pump(const Duration(seconds: 2));
      expect(player.state.playing, isFalse);
    });
  });

  testWidgets('stays paused where it was after standby', (tester) async {
    await playing(tester, (state, player) async {
      await leave(tester);
      tellTvScreen('asleep', plugged: true, sleptAt: clock.now());
      await tester.pump(const Duration(seconds: 5));
      expect(player.state.playing, isFalse);
      await state.debugSuspendForTvBackgroundForTesting();
      expect(player.stopCalls, 1);

      await comeBack(tester, () => player.openCalls == 1);
      expect(player.openCalls, 1, reason: 'the picture is back');
      expect(player.openedPlaying, isFalse);
      expect(player.state.playing, isFalse);
      expect(player.state.position, const Duration(seconds: 121));
      expect(state.chromeController.controlsVisible, isTrue);
      final note = PlaybackStartTrace.instance.facts.firstWhere((fact) => fact.$1 == 'Fernseher').$2;
      expect(note, allOf(startsWith('erkannt'), contains('Standby'), contains('bleibt pausiert')));
    });
  });

  testWidgets('goes on by itself after a trip out of the app', (tester) async {
    await playing(tester, (state, player) async {
      await leave(tester);
      expect(player.state.playing, isFalse);
      await comeBack(tester, () => player.state.playing);
      expect(player.state.playing, isTrue);
    });
  });

  testWidgets('a room plays on without the TV that is off', (tester) async {
    final client = _Client();
    final relay = FakeOwpRelay();
    final room = WatchTogetherProvider(
      clientFor: (_) => client,
      partyFactory: relay.party,
      clientName: () async => 'Plezy/1.0',
      displayName: () => 'Anna',
    );
    final created = room.createRoom();
    await tester.pump(const Duration(milliseconds: 100));
    expect(await created, FakeOwpRelay.code);
    room.setControl(owp.Control.everyone);
    await tester.pump(const Duration(milliseconds: 50));

    await playing(tester, watchTogether: room, client: client, (state, player) async {
      expect(room.isFollowing, isTrue);
      expect(room.play(), isTrue);
      await tester.pump(const Duration(seconds: 1));
      expect(relay.phase, 'playing');
      expect(player.state.playing, isTrue);

      tellTvScreen('plug', plugged: false);
      await tester.pump(const Duration(seconds: 6));
      expect(player.state.playing, isFalse);
      expect(relay.sent('pause'), isEmpty, reason: 'the others watch on');
      expect(room.isFollowing, isFalse);

      tellTvScreen('plug', plugged: true);
      await tester.pump(const Duration(seconds: 2));
      expect(room.isFollowing, isTrue);
    });
    room.dispose();
    await tester.pump(const Duration(milliseconds: 500));
  });
}

class _Player extends FakeSyncPlayer {
  _Player() : super(playing: true, position: const Duration(seconds: 121), duration: const Duration(minutes: 40));

  int openCalls = 0;
  int stopCalls = 0;
  bool? openedPlaying;

  @override
  Future<void> stop() async {
    stopCalls++;
    setPosition(Duration.zero);
    emitPlaying(false);
  }

  @override
  String get playerType => 'mpv';

  @override
  bool get needsDecoderRefreshAfterDisplaySwitch => false;

  @override
  Future<void> setProperty(String name, String value) async {}

  @override
  Future<String?> getProperty(String name) async => null;

  @override
  Future<void> updateFrame() async {}

  @override
  Future<void> awaitDisplayModeSwitch({int extraDelayMs = 0}) async {}

  @override
  Future<void> clearVideoFrameRate() async {}

  @override
  Future<bool> requestAudioFocus() async => true;

  @override
  Future<void> open(
    Media media, {
    bool play = true,
    bool isLive = false,
    List<SubtitleTrack>? externalSubtitles,
    Duration? timelineDuration,
    Duration timelineOffset = Duration.zero,
  }) async {
    openCalls++;
    openedPlaying = play;
    setPosition(media.start ?? Duration.zero);
    emitPlaying(play);
    emitFileStarted();
    emitPlaybackRestart();
  }

  @override
  Future<void> selectSubtitleTrack(SubtitleTrack track) async {}
}

class _Client with PlaybackReportRecorder implements MediaServerClient {
  @override
  ServerId get serverId => ServerId('srv-1');
  @override
  String get serverName => 'Server';
  @override
  MediaBackend get backend => MediaBackend.jellyfin;
  @override
  ServerCapabilities get capabilities => ServerCapabilities.jellyfin;
  @override
  double get watchedThreshold => 0.9;
  @override
  Future<ExternalIds> fetchExternalIds(String itemId) async => const ExternalIds();
  @override
  bool get marksWatchedOnPlaybackStopped => true;
  @override
  Map<String, String> get streamHeaders => const {};

  @override
  Future<PlaybackInitializationResult> getPlaybackInitialization(PlaybackInitializationOptions options) async =>
      PlaybackInitializationResult(availableVersions: const [], videoUrl: 'https://example.invalid/film');

  @override
  Future<void> onPlaybackReport(PlaybackReportCall call) async {}

  @override
  void close() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
