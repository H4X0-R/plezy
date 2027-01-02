import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/mpv/models.dart';
import 'package:plezy/mpv/player/player_native.dart';
import 'package:plezy/services/settings_service.dart';

import '../test_helpers/mock_player_channels.dart';
import '../test_helpers/prefs.dart';

/// Custom fork: a spare player on a TV has the film open before Play is
/// pressed, and only lets it go then.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    await SettingsService.getInstance();
    PlayerNative.goesOnWithin = const Duration(seconds: 2);
  });

  const film = Media('http://127.0.0.1:1/a/film.mkv', start: Duration(seconds: 90), headers: {'X-Plex-Token': 'abc'});

  Future<void> withPlayer(
    Future<void> Function(PlayerNative player, List<MethodCall> calls) body, {
    String? refusal,
  }) async {
    final calls = <MethodCall>[];
    var entry = 0;
    await withMockPlayerChannels(
      methodChannelName: 'com.plezy/mpv_player',
      eventChannelName: 'com.plezy/mpv_player/events',
      methodHandler: (call) async {
        calls.add(call);
        if (call.method == 'initialize') return true;
        if (call.method == 'standBy') return refusal;
        if (call.method == 'command' && ((call.arguments as Map)['args'] as List).first == 'loadfile') {
          return {'playlistEntryId': ++entry};
        }
        return null;
      },
      testBody: () async {
        final player = PlayerNative();
        try {
          await body(player, calls);
        } finally {
          await player.dispose();
        }
      },
    );
  }

  List<List<Object?>> commands(List<MethodCall> calls, String name) => [
    for (final call in calls)
      if (call.method == 'command' && ((call.arguments as Map)['args'] as List).first == name)
        List<Object?>.from((call.arguments as Map)['args'] as List),
  ];

  List<String> writes(List<MethodCall> calls) => [
    for (final call in calls)
      if (call.method == 'setProperty') '${(call.arguments as Map)['name']}=${(call.arguments as Map)['value']}',
  ];

  Future<String?> standBy(PlayerNative player, {int? audio = 2, int? subtitle = 1}) =>
      player.standBy(film, startAtKeyframe: true, firstPictureAlone: true, audioTrack: audio, subtitleTrack: subtitle);

  Future<int?> open(PlayerNative player, {Media media = film, int? audio = 2, bool play = true}) {
    player.relaysWrites = true;
    return player.open(
      media,
      play: play,
      startAtKeyframe: true,
      firstPictureAlone: true,
      audioTrack: audio,
      subtitleTrack: 1,
    );
  }

  /// What the core says about a file up to its first picture.
  void load(PlayerNative player, {int id = 1}) {
    player
      ..handlePlayerEvent('start-file', {'sourceId': id})
      ..handlePropertyChange('duration', 100.0, sourceId: id)
      ..handlePropertyChange('duration', 7200.0, sourceId: id)
      ..handlePlayerEvent('file-loaded', {'sourceId': id});
  }

  test('the file waits silent, and the same one only has to be let go', () async {
    await withPlayer((player, calls) async {
      expect(await standBy(player), isNull);
      final options = commands(calls, 'loadfile').single.last! as String;
      expect(options, allOf(contains('start-standby=yes'), contains('cache=no'), contains('start=90.0')));
      load(player);
      expect(player.isStandingBy, isTrue);
      calls.clear();

      final told = <String>[];
      player.streams.fileStarted.listen((_) => told.add('start'));
      player.streams.fileLoaded.listen((_) => told.add('loaded'));
      player.streams.playbackRestart.listen((_) => told.add('picture'));
      await pumpEventQueue();
      expect(told, isEmpty, reason: 'nobody is to hear of it before the page opens it');

      expect(await open(player), 1);
      await pumpEventQueue();
      expect(commands(calls, 'loadfile'), isEmpty);
      expect(writes(calls), containsAllInOrder(['cache=auto', 'start-standby=no', 'pause=no']));
      expect(told, ['start', 'loaded']);
      expect(player.state.duration, const Duration(hours: 2));
      expect(player.wentOnFromStandBy, isTrue);

      player.handlePlayerEvent('playback-restart', {'sourceId': 1});
      await pumpEventQueue();
      expect(told.last, 'picture');
    });
  });

  test('let go before it is loaded, the rest arrives as ever', () async {
    await withPlayer((player, calls) async {
      await standBy(player);
      player.handlePlayerEvent('start-file', {'sourceId': 1});
      final loaded = player.streams.fileLoaded.first;
      expect(await open(player), 1);
      player.handlePlayerEvent('file-loaded', {'sourceId': 1});
      await loaded;
      expect(commands(calls, 'loadfile'), hasLength(1));
    });
  });

  test('other headers are the same file, anything else is not', () async {
    Future<int> loads(Future<void> Function(PlayerNative player) openIt) async {
      var count = 0;
      await withPlayer((player, calls) async {
        await standBy(player);
        load(player);
        calls.clear();
        await openIt(player);
        final sent = commands(calls, 'loadfile');
        count = sent.length;
        for (final args in sent) {
          expect(args.last, isNot(contains('start-standby')));
        }
        expect(player.wentOnFromStandBy, sent.isEmpty);
      });
      return count;
    }

    Media at(int seconds, [String name = 'film']) => Media(
      'http://127.0.0.1:1/a/$name.mkv',
      start: Duration(seconds: seconds),
      headers: const {'X-Plex-Token': 'z'},
    );
    expect(await loads((player) => open(player, media: at(90))), 0);
    expect(await loads((player) => open(player, media: at(91))), 1);
    expect(await loads((player) => open(player, media: at(90, 'other'))), 1);
    expect(await loads((player) => open(player, audio: 1)), 1);
    expect(await loads((player) => open(player, play: false)), 1);
  });

  test('a file that failed is opened anew', () async {
    await withPlayer((player, calls) async {
      await standBy(player);
      player
        ..handlePlayerEvent('start-file', {'sourceId': 1})
        ..handlePlayerEvent('end-file', {'sourceId': 1, 'reason': 'error'});
      expect(player.isStandingBy, isFalse);
      calls.clear();
      expect(await open(player), 2);
      expect(commands(calls, 'loadfile'), hasLength(1));
    });
  });

  test('without its picture the file is opened anew', () async {
    PlayerNative.goesOnWithin = const Duration(milliseconds: 50);
    await withPlayer((player, calls) async {
      await standBy(player);
      load(player);
      calls.clear();
      await open(player);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      final again = commands(calls, 'loadfile').single;
      expect(again.last, allOf(contains('start=90.0'), isNot(contains('start-standby'))));
      expect(player.wentOnFromStandBy, isFalse);
    });
    await withPlayer((player, calls) async {
      await standBy(player);
      load(player);
      calls.clear();
      await open(player);
      player.handlePlayerEvent('picture-shown', null);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(commands(calls, 'loadfile'), isEmpty);
    });
  });

  test('not wanted any more it is closed, once', () async {
    await withPlayer((player, calls) async {
      await player.endStandBy();
      expect(commands(calls, 'stop'), isEmpty);
      await standBy(player);
      load(player);
      await player.endStandBy();
      await player.endStandBy();
      expect(commands(calls, 'stop'), hasLength(1));
      expect(player.isStandingBy, isFalse);
      calls.clear();
      await open(player);
      expect(commands(calls, 'loadfile'), hasLength(1));
    });
  });

  test('refused by the device nothing is opened, and a page that was quicker is left alone', () async {
    await withPlayer(refusal: 'nur 120 MB frei', (player, calls) async {
      expect(await standBy(player), 'nur 120 MB frei');
      expect(commands(calls, 'loadfile'), isEmpty);
    });
    await withPlayer((player, calls) async {
      final standing = standBy(player);
      await open(player);
      await standing;
      expect(commands(calls, 'loadfile').where((args) => '${args.last}'.contains('start-standby')), isEmpty);
      expect(player.isStandingBy, isFalse);
    });
  });
}
