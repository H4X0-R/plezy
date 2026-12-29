import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/mpv/mpv.dart';
import 'package:plezy/mpv/player/player_native.dart';
import 'package:plezy/services/settings_service.dart';

import '../test_helpers/mock_player_channels.dart';
import '../test_helpers/prefs.dart';

/// Custom fork: a subtitle downloaded during the video joins it. The player
/// reads it from this device and lists it under its address on the server.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    await SettingsService.getInstance();
  });

  const openedWith = 'https://plex.example.com/library/streams/7.srt?X-Plex-Token=t';
  const address = 'https://plex.example.com/library/streams/8.srt?X-Plex-Token=t';
  const file = '/cache/added_subtitles/8.srt';
  final added = SubtitleTrack.uri(address, title: 'Deutsch (SRT)', language: 'deu', codec: 'srt');

  Map<String, Object?> row(int id, String filename) => {
    'type': 'sub',
    'id': id,
    'codec': 'subrip',
    'external': true,
    'external-filename': filename,
    'title': '$id.srt',
    'selected': false,
  };

  Future<void> withPlayer(
    Future<void> Function(PlayerNative player, List<List<String>> commands) body, {
    void Function(PlayerNative player, List<String> args)? onCommand,
  }) async {
    late PlayerNative player;
    final commands = <List<String>>[];
    await withMockPlayerChannels(
      methodChannelName: 'com.plezy/mpv_player',
      eventChannelName: 'com.plezy/mpv_player/events',
      methodHandler: (MethodCall call) async {
        if (call.method == 'command') {
          final args = ((call.arguments as Map)['args'] as List).cast<String>();
          commands.add(args);
          onCommand?.call(player, args);
        }
        return call.method == 'initialize' ? true : null;
      },
      testBody: () async {
        player = PlayerNative();
        try {
          await body(player, commands);
        } finally {
          await player.dispose();
        }
      },
    );
  }

  test('opened from a copy on this device it keeps its server address', () async {
    await withPlayer((player, commands) async {
      await player.open(
        Media('https://example.test/film.mkv'),
        externalSubtitles: [added],
        subtitleCopies: {address: file},
      );
      player.handlePlayerEvent('start-file', const {});
      player.handlePropertyChange('track-list', [row(1, file)]);
      final track = player.state.tracks.subtitle.single;
      expect(track.uri, address);
      expect(track.title, 'Deutsch (SRT)');
    });
  });

  test('is added without being selected and keeps its server address', () async {
    await withPlayer(
      (player, commands) async {
        await player.open(
          Media('https://example.test/film.mkv'),
          externalSubtitles: [SubtitleTrack.uri(openedWith, title: 'English (SRT)', language: 'eng')],
        );
        player.handlePlayerEvent('start-file', const {});
        player.handlePropertyChange('track-list', [row(1, openedWith)]);
        commands.clear();

        expect(await player.addSubtitleToRunningVideo(added, path: file), isTrue);

        expect(commands, [
          ['sub-add', file, 'auto'],
        ]);
        final tracks = player.state.tracks.subtitle;
        expect(tracks.map((track) => track.uri), [openedWith, address]);
        expect(tracks.map((track) => track.title), ['English (SRT)', 'Deutsch (SRT)']);
        expect(tracks.last.isExternal, isTrue);
        expect(tracks.last.id, '2');
      },
      onCommand: (player, args) {
        if (args.first == 'sub-add') player.handlePropertyChange('track-list', [row(1, openedWith), row(2, file)]);
      },
    );
  });

  test('is not added a second time', () async {
    await withPlayer(
      (player, commands) async {
        expect(await player.addSubtitleToRunningVideo(added, path: file), isTrue);
        expect(await player.addSubtitleToRunningVideo(added, path: file), isTrue);
        expect(commands.where((args) => args.first == 'sub-add'), hasLength(1));
      },
      onCommand: (player, args) {
        if (args.first == 'sub-add') player.handlePropertyChange('track-list', [row(1, file)]);
      },
    );
  });

  test('reports a file the player never lists', () async {
    await withPlayer((player, commands) async {
      fakeAsync((async) {
        bool? result;
        player.addSubtitleToRunningVideo(added, path: file).then((value) => result = value);
        async.elapse(const Duration(seconds: 2));
        expect(result, isNull);
        async.elapse(const Duration(seconds: 2));
        expect(result, isFalse);
      });
    });
  });

  test('passes on that the player could not open the file', () async {
    await withPlayer(
      (player, commands) async {
        await expectLater(player.addSubtitleToRunningVideo(added, path: file), throwsA(isA<PlatformException>()));
        expect(player.state.tracks.subtitle, isEmpty);
      },
      onCommand: (player, args) {
        if (args.first == 'sub-add') throw PlatformException(code: 'COMMAND_FAILED');
      },
    );
  });
}
