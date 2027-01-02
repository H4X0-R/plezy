import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/media/media_backend.dart';
import 'package:plezy/media/media_source_info.dart';
import 'package:plezy/media/server_capabilities.dart';
import 'package:plezy/models/transcode_quality_preset.dart';
import 'package:plezy/mpv/mpv.dart';
import 'package:plezy/utils/active_client_scope.dart';
import 'package:plezy/providers/account_preferences_controller.dart';
import 'package:plezy/providers/companion_remote_provider.dart';
import 'package:plezy/providers/multi_server_provider.dart';
import 'package:plezy/providers/offline_mode_provider.dart';
import 'package:plezy/providers/playback_state_provider.dart';
import 'package:plezy/screens/video_player_screen.dart';
import 'package:plezy/services/device_subtitles.dart';
import 'package:plezy/services/download_storage_service.dart';
import 'package:plezy/services/home_subtitles.dart';
import 'package:plezy/services/music/music_playback_service.dart';
import 'package:plezy/services/offline_watch_sync_service.dart';
import 'package:plezy/services/playback_coordinator.dart';
import 'package:plezy/services/playback_initialization_types.dart';
import 'package:plezy/services/playback_prewarmer.dart';
import 'package:plezy/services/playback_subtitle_resolver.dart';
import 'package:plezy/services/plex_client.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/widgets/video_controls/video_controls.dart';
import 'package:provider/provider.dart';

import '../../test_helpers/io_fakes.dart';
import '../../test_helpers/media_items.dart';
import '../../test_helpers/mock_player_channels.dart';
import '../../test_helpers/multi_server_fixtures.dart';
import '../../test_helpers/playback_report_fakes.dart';
import '../../test_helpers/prefs.dart';
import '../../test_helpers/stub_music_playback_service.dart';
import '../../test_helpers/watch_together_fakes.dart';

/// Custom fork: a subtitle downloaded during the video joins it while it plays.
/// Only where that does not work is the video opened again.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late PathProviderPlatform previousPathProvider;
  late AppDatabase db;

  setUp(() async {
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    DownloadStorageService.resetForTesting();
    await SettingsService.getInstance();
    root = await Directory.systemTemp.createTemp('added_subtitle_test_');
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = FakePathProvider(root);
    await DownloadStorageService.instance.initialize(SettingsService.instance);
    db = AppDatabase.forTesting(NativeDatabase.memory());
  });

  tearDown(() async {
    await db.close();
    DownloadStorageService.resetForTesting();
    SettingsService.resetForTesting();
    PathProviderPlatform.instance = previousPathProvider;
    await root.delete(recursive: true);
  });

  final downloaded = _row(8, 'Deutsch (SRT)');
  final choice = PlaybackSourceSubtitleChoice.source(downloaded.id);

  Future<PlaybackSourceChangeOutcome> settle(WidgetTester tester, Future<PlaybackSourceChangeOutcome> switching) async {
    PlaybackSourceChangeOutcome? outcome;
    unawaited(switching.then((value) => outcome = value));
    // Files and the database need turns of the real event loop.
    for (var i = 0; i < 400 && outcome == null; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      if (outcome == null) await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 2)));
    }
    return outcome!;
  }

  /// Opens a video, then has [downloaded] arrive during it.
  Future<PlaybackSourceChangeOutcome> run(
    WidgetTester tester, {
    required _Player player,
    required _Client client,
    MediaSubtitleTrack? added,
    Future<void> Function(VideoPlayerScreenState state)? afterwards,
    Future<void> Function()? onlyOpened,
  }) async {
    final multi = testMultiServer(clients: [client]);
    final offlineWatch = OfflineWatchSyncService(database: db, serverManager: multi.manager);
    final offlineMode = OfflineModeProvider(multi.manager, multiServerProvider: multi.provider);
    final accountPreferences = AccountPreferencesController();
    final initializationHold = Completer<void>();
    Future<void> holdInitialization() => initializationHold.future;
    PlaybackCoordinator.instance.registerMusicSession(stopAndDispose: holdInitialization);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      PlaybackCoordinator.instance.unregisterMusicSession(holdInitialization);
      initializationHold.complete();
      await tester.pump();
      offlineWatch.dispose();
      offlineMode.dispose();
      accountPreferences.dispose();
      await player.dispose();
    });

    late PlaybackSourceChangeOutcome outcome;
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
              ChangeNotifierProvider<OfflineModeProvider>.value(value: offlineMode),
              ChangeNotifierProvider<MusicPlaybackService>(create: (_) => StubMusicPlaybackService()),
              ChangeNotifierProvider(create: (_) => CompanionRemoteProvider()),
              Provider<AppDatabase>.value(value: db),
            ],
            child: MaterialApp(
              home: VideoPlayerScreen(
                key: key,
                metadata: testMediaItem(id: 'film', serverId: 'srv-1', backend: MediaBackend.plex),
                selectedQualityPreset: TranscodeQualityPreset.p720_2mbps,
                selectedAudioStreamId: 1,
              ),
            ),
          ),
        );
        final state = key.currentState!;
        state.player = player;
        player.emitPlaybackRestart();
        await tester.pump();

        // Gives the screen its session, as opening the video does.
        final opened = await settle(
          tester,
          state.debugSwitchPlaybackSourceForTesting(newPreset: TranscodeQualityPreset.original),
        );
        expect(opened, PlaybackSourceChangeOutcome.applied);
        expect(player.opens, 1);
        if (onlyOpened != null) {
          outcome = opened;
          await onlyOpened();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          return;
        }
        expect(DeviceSubtitles.choice, isNull, reason: 'only a pick of the viewer is remembered');
        client.selected.clear();
        player.selectedSubtitles.clear();
        client.rows = [downloaded];

        outcome = await settle(
          tester,
          state.debugSwitchPlaybackSourceForTesting(
            newSubtitleChoice: added == null ? choice : PlaybackSourceSubtitleChoice.source(added.id),
            addedSubtitle: added ?? downloaded,
          ),
        );
        await afterwards?.call(state);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
    return outcome;
  }

  testWidgets('joins the running video and is selected', (tester) async {
    final player = _AddingPlayer();
    final client = _Client();
    final outcome = await run(
      tester,
      player: player,
      client: client,
      afterwards: (state) async {
        // Later picks find it like any other track of this video.
        expect(DeviceSubtitles.choice, 'de');
        final off = state.debugSwitchPlaybackSourceForTesting(
          newSubtitleChoice: const PlaybackSourceSubtitleChoice.off(),
        );
        expect(await settle(tester, off), PlaybackSourceChangeOutcome.applied);
        expect(DeviceSubtitles.choice, '');
        final again = state.debugSwitchPlaybackSourceForTesting(newSubtitleChoice: choice);
        expect(await settle(tester, again), PlaybackSourceChangeOutcome.applied);
      },
    );

    expect(outcome, PlaybackSourceChangeOutcome.applied);
    expect(player.opens, 1, reason: 'the video goes on');
    expect(player.addedPaths, hasLength(1));
    expect(player.addedTexts, ['text of ${downloaded.key}'], reason: 'the file lies here before the player gets it');
    expect(player.selectedSubtitles, ['2', 'no', '2']);
    expect(client.selected, [8, 0, 8], reason: 'the server remembers the choice');
    expect(DeviceSubtitles.choice, 'de', reason: 'and so does the device');
  });

  testWidgets('opens the video again when the player does not take the file', (tester) async {
    final player = _AddingPlayer(takesFiles: false);
    final client = _Client();
    expect(await run(tester, player: player, client: client), PlaybackSourceChangeOutcome.applied);
    expect(player.addedPaths, hasLength(1));
    expect(player.opens, 2);
    expect(DeviceSubtitles.choice, 'de');
  });

  testWidgets('opens the video again when the file cannot be fetched', (tester) async {
    final player = _AddingPlayer();
    final client = _Client(failsDownload: true);
    expect(await run(tester, player: player, client: client), PlaybackSourceChangeOutcome.applied);
    expect(player.addedPaths, isEmpty);
    expect(player.opens, 2);
  });

  testWidgets('opens the video again on a player that cannot add files', (tester) async {
    final player = _Player();
    final client = _Client();
    expect(await run(tester, player: player, client: client), PlaybackSourceChangeOutcome.applied);
    expect(client.downloads, isEmpty);
    expect(player.opens, 2);
  });

  testWidgets('one from the home server joins with the text it came with', (tester) async {
    final player = _AddingPlayer();
    final client = _Client();
    final fromHome = HomeSubtitleTrack('1\nHallo äöü', languageCode: 'de', name: 'Deutsch');
    final outcome = await run(
      tester,
      player: player,
      client: client,
      added: fromHome,
      afterwards: (state) async {
        final off = state.debugSwitchPlaybackSourceForTesting(
          newSubtitleChoice: const PlaybackSourceSubtitleChoice.off(),
        );
        expect(await settle(tester, off), PlaybackSourceChangeOutcome.applied);
        final again = state.debugSwitchPlaybackSourceForTesting(
          newSubtitleChoice: PlaybackSourceSubtitleChoice.source(fromHome.id),
        );
        expect(await settle(tester, again), PlaybackSourceChangeOutcome.applied);
      },
    );
    expect(outcome, PlaybackSourceChangeOutcome.applied);
    expect(player.opens, 1);
    expect(player.addedTexts, ['1\nHallo äöü']);
    expect(client.downloads, isEmpty);
    expect(client.selected, [0], reason: 'the server does not know it');
  });

  testWidgets('one from the home server never has the video opened again', (tester) async {
    final player = _AddingPlayer(takesFiles: false);
    final client = _Client();
    final fromHome = HomeSubtitleTrack('1\nHallo', languageCode: 'de', name: 'Deutsch');
    final outcome = await run(tester, player: player, client: client, added: fromHome);
    expect(outcome, PlaybackSourceChangeOutcome.unavailable);
    expect(player.opens, 1);
    expect(client.selected, isEmpty);
  });

  group('a file that was not fetched ahead', () {
    final wanted = _row(8, 'Deutsch (SRT)', selected: true);
    final audio = MediaAudioTrack(id: 1, index: 1, languageCode: 'deu', selected: true);

    Future<void> opens(WidgetTester tester, _AddingPlayer player, _Client client) => run(
      tester,
      player: player,
      client: client..rows = [wanted],
      onlyOpened: () async {
        for (var i = 0; i < 200 && player.addedPaths.isEmpty; i++) {
          await tester.pump(const Duration(milliseconds: 20));
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 2)));
        }
      },
    );

    setUp(() => PlaybackPrewarmer.instance.subtitles.resetForTesting());

    testWidgets('does not hold up the start and joins the running video', (tester) async {
      final player = _AddingPlayer();
      final client = _Client(audio: [audio]);
      await opens(tester, player, client);
      expect(player.openedWith, isEmpty);
      expect(client.downloads, [_address(wanted)]);
      expect(player.addedTexts, ['text of ${wanted.key}']);
    });

    testWidgets('is left to the player when the app cannot fetch it', (tester) async {
      final player = _AddingPlayer();
      await opens(tester, player, _Client(audio: [audio], failsDownload: true));
      expect(player.openedWith, isEmpty);
      expect(player.addedPaths, [_address(wanted)]);
    });

    testWidgets('opens with the video while the sound is not settled', (tester) async {
      final player = _AddingPlayer();
      await opens(tester, player, _Client());
      expect(player.openedWith, [_address(wanted)]);
      expect(player.addedPaths, isEmpty);
    });
  });

  testWidgets('leaves a transcode to the server', (tester) async {
    final player = _AddingPlayer();
    final client = _Client(isTranscoding: true);
    expect(await run(tester, player: player, client: client), PlaybackSourceChangeOutcome.applied);
    expect(client.downloads, isEmpty);
    expect(player.opens, 2);
  });
}

MediaSubtitleTrack _row(int id, String title, {bool selected = false}) => MediaSubtitleTrack(
  id: id,
  codec: 'srt',
  languageCode: 'deu',
  displayTitle: title,
  selected: selected,
  forced: false,
  key: '/library/streams/$id',
);

String _address(MediaSubtitleTrack row) => 'https://plex.example.com${row.key}.srt?X-Plex-Token=t';

class _Player extends FakeSyncPlayer {
  _Player() : super(playing: true, position: const Duration(seconds: 14), duration: const Duration(minutes: 40));

  int opens = 0;
  List<String?> openedWith = const [];
  Tracks tracks = const Tracks();
  final selectedSubtitles = <String>[];

  @override
  PlayerState get state => super.state.copyWith(tracks: tracks);

  @override
  bool get needsDecoderRefreshAfterDisplaySwitch => false;

  @override
  Future<void> stop() async => emitPlaying(false);

  @override
  Future<String?> getProperty(String name) async => null;

  @override
  Future<void> updateFrame() async {}

  @override
  Future<void> awaitDisplayModeSwitch({int extraDelayMs = 0}) async {}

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
    opens++;
    openedWith = [for (final subtitle in externalSubtitles ?? const <SubtitleTrack>[]) subtitle.uri];
    tracks = Tracks(
      subtitle: [
        const SubtitleTrack(id: '1', language: 'eng', codec: 'pgs'),
        for (final (index, subtitle) in (externalSubtitles ?? const <SubtitleTrack>[]).indexed)
          subtitle.copyWith(id: '${index + 2}'),
      ],
    );
    emitPlaying(play);
    emitFileStarted();
    emitPlaybackRestart();
  }

  @override
  Future<void> selectSubtitleTrack(SubtitleTrack track) async => selectedSubtitles.add(track.id);

  @override
  Future<void> selectSecondarySubtitleTrack(SubtitleTrack track) async {}

  @override
  Future<void> selectAudioTrack(AudioTrack track) async {}
}

class _AddingPlayer extends _Player implements RunningSubtitlePlayer {
  _AddingPlayer({this.takesFiles = true});

  final bool takesFiles;
  final _silent = StreamController<void>.broadcast();

  /// The fake's own say at once that the player is gone.
  @override
  PlayerStreams get streams {
    final base = super.streams;
    return PlayerStreams(
      playing: base.playing,
      completed: base.completed,
      buffering: base.buffering,
      position: base.position,
      duration: base.duration,
      seekable: base.seekable,
      buffer: base.buffer,
      volume: base.volume,
      rate: base.rate,
      tracks: base.tracks,
      track: base.track,
      log: base.log,
      error: base.error,
      audioDevice: base.audioDevice,
      audioDevices: base.audioDevices,
      bufferRanges: base.bufferRanges,
      playbackRestart: base.playbackRestart,
      fileStarted: base.fileStarted,
      primaryMediaReady: _silent.stream,
      fileLoaded: _silent.stream,
      fileLoadFailed: _silent.stream,
      backendSwitched: base.backendSwitched,
    );
  }

  @override
  Future<void> dispose({bool preserveDisplayMode = false}) async {
    unawaited(_silent.close());
    await super.dispose(preserveDisplayMode: preserveDisplayMode);
  }

  final addedPaths = <String>[];
  final addedTexts = <String>[];

  @override
  Future<bool> addSubtitleToRunningVideo(SubtitleTrack subtitle, {required String path}) async {
    addedPaths.add(path);
    if (File(path).existsSync()) addedTexts.add(File(path).readAsStringSync());
    if (!takesFiles) return false;
    tracks = tracks.copyWith(
      subtitle: [
        ...tracks.subtitle,
        subtitle.copyWith(id: '${tracks.subtitle.length + 1}'),
      ],
    );
    return true;
  }
}

class _Client with PlaybackReportRecorder implements PlexClient {
  _Client({this.failsDownload = false, this.isTranscoding = false, this.audio = const []});

  final List<MediaAudioTrack> audio;

  /// The external files the server knows by now.
  List<MediaSubtitleTrack> rows = const [];
  final bool failsDownload;
  final bool isTranscoding;

  final downloads = <String>[];
  final selected = <int?>[];

  @override
  ServerId get serverId => ServerId('srv-1');
  @override
  String get serverName => 'Server';
  @override
  MediaBackend get backend => MediaBackend.plex;
  @override
  ServerCapabilities get capabilities => ServerCapabilities.plex;
  @override
  PlexProfileScopeId profileScopeId = buildPlexProfileScopeId(serverId: ServerId('srv-1'), profileId: 'profile-a');
  @override
  String get scopedServerId => profileScopeId;
  @override
  double get watchedThreshold => 0.9;
  @override
  bool get marksWatchedOnPlaybackStopped => false;
  @override
  Map<String, String> get streamHeaders => const {};

  @override
  Future<bool> selectStreams(int partId, {int? audioStreamID, int? subtitleStreamID, bool automatic = false}) async {
    if (subtitleStreamID != null) selected.add(subtitleStreamID);
    return true;
  }

  @override
  PlaybackSubtitleSidecar? externalSubtitleSidecar(MediaSubtitleTrack row) => PlaybackSubtitleSidecar(
    sourceStreamId: row.id,
    preload: true,
    track: SubtitleTrack.uri(_address(row), title: row.displayTitle, language: row.languageCode, codec: row.codec),
  );

  @override
  Future<void> downloadExternalSubtitle(String url, String path) async {
    downloads.add(url);
    if (failsDownload) throw const HttpException('gone');
    await File(path).writeAsString('text of ${Uri.parse(url).path.replaceAll('.srt', '')}');
  }

  @override
  Future<PlaybackInitializationResult> getPlaybackInitialization(PlaybackInitializationOptions options) async {
    return PlaybackInitializationResult(
      availableVersions: const [],
      activeAudioStreamId: options.selectedAudioStreamId,
      videoUrl: 'https://example.invalid/film',
      isTranscoding: isTranscoding,
      mediaInfo: MediaSourceInfo(
        videoUrl: 'https://example.invalid/film',
        audioTracks: audio,
        subtitleTracks: [
          MediaSubtitleTrack(id: 7, codec: 'pgs', languageCode: 'eng', selected: false, forced: false),
          ...rows,
        ],
        chapters: const [],
        partId: 99,
      ),
      subtitleSidecars: [for (final row in rows) externalSubtitleSidecar(row)!],
    );
  }

  @override
  Future<void> onPlaybackReport(PlaybackReportCall call) async {}

  @override
  Future<void> closeGracefully({Duration drainTimeout = const Duration(seconds: 5)}) async {}

  @override
  void close() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
