import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/mpv/models.dart';
import 'package:plezy/mpv/player/player_native.dart';
import 'package:plezy/services/playback_start_trace.dart';
import 'package:plezy/services/player_presets.dart';
import 'package:plezy/services/settings_service.dart';

import '../test_helpers/mock_player_channels.dart';
import '../test_helpers/prefs.dart';

/// Custom fork: a spare player on a TV gets the page's options ahead of time.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SettingsService settings;

  setUp(() async {
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    settings = await SettingsService.getInstance();
  });

  Future<void> withPlayer(
    Future<void> Function(PlayerNative player, List<MethodCall> calls) body, {
    Set<String> refused = const {},
  }) async {
    final calls = <MethodCall>[];
    await withMockPlayerChannels(
      methodChannelName: 'com.plezy/mpv_player',
      eventChannelName: 'com.plezy/mpv_player/events',
      methodHandler: (call) async {
        calls.add(call);
        if (call.method == 'initialize') return true;
        if (call.method == 'setProperty' && refused.contains((call.arguments as Map)['name'])) {
          throw PlatformException(code: 'SET_PROPERTY_FAILED');
        }
        if (call.method == 'command' && ((call.arguments as Map)['args'] as List).first == 'loadfile') {
          return {'playlistEntryId': 1};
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

  List<String> writes(List<MethodCall> calls) => [
    for (final call in calls)
      if (call.method == 'setProperty') '${(call.arguments as Map)['name']}=${(call.arguments as Map)['value']}',
  ];

  List<List<Object?>> commands(List<MethodCall> calls) => [
    for (final call in calls)
      if (call.method == 'command') List<Object?>.from((call.arguments as Map)['args'] as List),
  ];

  test('the page leaves out what a preset has written, and only that', () async {
    await withPlayer((player, calls) async {
      player.preset('sub-pos', '100');
      player.preset('volume', '100.0');
      await pumpEventQueue();
      expect(writes(calls), ['sub-pos=100', 'volume=100.0']);
      calls.clear();

      player.relaysWrites = true;
      await player.setProperty('sub-pos', '100');
      await player.setVolume(100);
      await player.setProperty('sub-bold', 'no');
      await pumpEventQueue();
      expect(writes(calls), ['sub-bold=no']);
      expect(player.presetsUsed, 2);
      expect(player.state.volume, 100);
    });
  });

  test('a value of its own is written, and so is the way back to the preset', () async {
    await withPlayer((player, calls) async {
      player.preset('volume-max', '100');
      await pumpEventQueue();
      calls.clear();

      player.relaysWrites = true;
      await player.setProperty('volume-max', '130');
      await player.setProperty('volume-max', '100');
      await pumpEventQueue();
      expect(writes(calls), ['volume-max=130', 'volume-max=100']);
    });
  });

  test('a refused preset is written again', () async {
    await withPlayer(refused: {'sub-color'}, (player, calls) async {
      player.preset('sub-color', '#FFFFFF');
      await pumpEventQueue();
      calls.clear();

      player.relaysWrites = true;
      await player.setProperty('sub-color', '#FFFFFF');
      await pumpEventQueue();
      expect(writes(calls), ['sub-color=#FFFFFF']);
    });
  });

  test('while a video runs every write goes out', () async {
    await withPlayer((player, calls) async {
      player.preset('sub-pos', '100');
      await pumpEventQueue();
      calls.clear();

      await player.setProperty('sub-pos', '100');
      expect(writes(calls), ['sub-pos=100']);
    });
  });

  test('headers go with the file on a TV, for every later file as well', () async {
    await withPlayer((player, calls) async {
      const name = "Tom's TV, Küche";
      player.relaysWrites = true;
      await player.open(const Media('http://plex/1', headers: {'X-Plex-Device-Name': name, 'X-Plex-Token': 'abc'}));
      player.relaysWrites = false;
      await player.open(const Media('http://plex/2', headers: {'X-Plex-Token': 'def'}));

      final sent = commands(calls);
      expect(sent.where((args) => args.first == 'change-list'), isEmpty);
      final loads = sent.where((args) => args.first == 'loadfile').toList();
      expect(loads, hasLength(2));
      // The length counts bytes, and the comma in the name is escaped.
      const list = "X-Plex-Device-Name: Tom's TV\\, Küche,X-Plex-Token: abc";
      expect(loads.first.last, contains('http-header-fields=%${list.length + 1}%$list'));
      expect(loads.last.last, contains('http-header-fields=%17%X-Plex-Token: def'));
    });
  });

  test('on a TV the place to start goes with the file as well', () async {
    await withPlayer((player, calls) async {
      player.relaysWrites = true;
      await player.open(const Media('http://plex/1', start: Duration(milliseconds: 1248581)));
      await player.open(const Media('http://plex/2'));
      expect(writes(calls).where((write) => write.startsWith('start=')), isEmpty);
      final loads = commands(calls).where((args) => args.first == 'loadfile').toList();
      expect(loads.first.last, contains(',start=1248.581,'));
      expect(loads.last.last, isNot(contains('start=')));
    });
  });

  test('passthrough set ahead is taken back when the page wants none', () async {
    await withPlayer((player, calls) async {
      player.preset('audio-spdif', 'ac3');
      player.relaysWrites = true;
      await player.setAudioNormalization(true);
      await pumpEventQueue();
      expect(writes(calls), containsAllInOrder(['audio-spdif=ac3', 'audio-spdif=']));
    });
  });

  test('elsewhere headers are still sent on their own', () async {
    await withPlayer((player, calls) async {
      await player.open(const Media('http://plex/1', headers: {'X-Plex-Token': 'abc'}));
      final sent = commands(calls);
      expect(sent.where((args) => args.first == 'change-list'), hasLength(2));
      expect(sent.last.last, isNot(contains('http-header-fields')));
    });
  });

  test('presets cover each option once and follow the settings', () async {
    await settings.write(SettingsService.subtitlePosition, 90);
    await settings.write(SettingsService.maxVolume, 150);
    final presets = playerPresets(settings);
    final names = [for (final (name, _) in presets) name];
    expect(names.toSet(), hasLength(names.length));
    expect(presets, contains(('sub-pos', '90')));
    expect(presets, contains(('volume-max', '150')));
    expect(presets, contains(('demuxer-hysteresis-secs', '0')));
    await settings.write(SettingsService.mpvConfigText, 'demuxer-hysteresis-secs=2');
    expect([for (final (name, _) in playerPresets(settings)) name], isNot(contains('demuxer-hysteresis-secs')));
    expect(names.indexOf('volume-max'), lessThan(names.indexOf('volume')));
  });

  test('the start text never shows request headers', () async {
    await settings.write(PlaybackStartTrace.pref, true);
    final trace = PlaybackStartTrace.instance..begin('Start');
    trace.importPlayerLog(trace.run, '''
[   0.100][v][cplayer] Set property: log-file="/x" -> 1
[   0.200][v][cplayer] Run command: loadfile, flags=64, args=[url="http://127.0.0.1:1/geheim/x", flags="replace", index="-1", options="sid=no,http-header-fields=%30%X-Plex-Token: abcdefgh,X-Plex-Client-Identifier: ijkl"]
[   0.300][v][cplayer] Setting option 'http-header-fields' = 'X-Plex-Token: abcdefgh' (flags = 4) -> 1
''', setAt: Duration.zero);
    final text = trace.report(heading: 'Test');
    expect(text, contains('http-header-fields…'));
    for (final secret in ['abcdefgh', 'ijkl', 'geheim']) {
      expect(text, isNot(contains(secret)));
    }
  });
}
