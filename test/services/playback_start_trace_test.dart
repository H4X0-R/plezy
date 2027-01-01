import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/services/playback_start_trace.dart';
import 'package:plezy/services/settings_service.dart';

import '../test_helpers/prefs.dart';

/// Custom fork: the measured start.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final trace = PlaybackStartTrace.instance;

  setUp(() async {
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    await (await SettingsService.getInstance()).write(SettingsService.measureStartTimes, true);
  });

  test('is wanted with either switch', () async {
    final settings = SettingsService.instance;
    expect(PlaybackStartTrace.wantsPlayerLog, isTrue);
    await settings.write(SettingsService.measureStartTimes, false);
    expect(PlaybackStartTrace.wantsPlayerLog, isFalse);
    await settings.write(SettingsService.showPerformanceOverlay, true);
    expect(PlaybackStartTrace.wantsPlayerLog, isTrue);
  });

  test('a player closed before the first picture ends its own start only', () {
    trace.begin('Start');
    final old = trace.run;
    trace.begin('Start');
    trace.abandonOf(old);
    expect(trace.isRunning, isTrue, reason: 'the next video took over');

    trace.abandonOf(trace.run);
    expect(trace.isRunning, isFalse);
    expect(trace.abandoned, isTrue);
    expect(trace.shortTotal, isNull);

    trace.begin('Start');
    expect(trace.abandoned, isFalse);
    trace.finish();
    trace.abandonOf(trace.run);
    expect(trace.abandoned, isFalse, reason: 'closing a started video changes nothing');
    expect(trace.shortTotal, matches(RegExp(r'^\d+ ms$')));
  });

  test('a start whose time says nothing is not shown', () {
    trace.begin('Start', showTotal: false);
    trace.finish();
    expect(trace.shortTotal, isNull);
    trace.begin('Start');
    trace.finish();
    expect(trace.shortTotal, isNotNull);
  });

  test('the log of a sound that joins the running picture', () {
    trace.begin('Start');
    trace.finish();
    trace.importPlayerLog(trace.run, """
[   1.000][v][cplayer] Set property: log-file="x" -> 1
[   1.100][v][cplayer] opening the audio output beside the video
[   1.300][v][cplayer] first video frame after restart shown
[   1.300][v][cplayer] playback restart complete @ 60.000000, audio=syncing, video=playing
[   1.310][v][vd] right after the picture
[   1.600][v][ao/audiotrack] device buffer: 48000 samples.
[   1.601][v][cplayer] audio ready
[   1.602][v][cplayer] starting the audio device beside the video
[   1.700][v][vd] later on
[   1.700][d][ao/audiotrack] a detail
[   1.900][v][cplayer] audio joins the video at 60.600000, skipped 600 ms, +0 ms off
[   1.900][v][cplayer] starting audio playback
[   3.200][v][cplayer] video follows the audio clock after 1300 ms (+1.0 ms), was up to +150 ms off
[   3.300][v][cplayer] Set property: volume=100 -> 1
[   3.500][v][cplayer] first video frame after restart shown
[   3.550][v][cplayer] audio ready
""", setAt: Duration.zero);

    expect(trace.facts, contains(('Bild sichtbar nach', '300 ms')));
    expect(trace.facts, contains(('Ton bereit nach', '900 ms')), reason: 'when it is heard, not when it is decoded');

    final text = trace.report(heading: 'Test');
    expect(text, contains('310 vd: right after the picture'));
    expect(text, contains('600 ao/audiotrack: device buffer'));
    expect(text, contains('900 cplayer: audio joins the video'));
    expect(text, contains('2200 cplayer: video follows the audio clock after 1300 ms'));
    expect(text, isNot(contains('later on')));
    expect(text, isNot(contains('volume')));
  });

  test('a first picture that went out alone is only told by the finished start', () {
    trace.begin('Start');
    trace.finish();
    trace.importPlayerLog(trace.run, """
[   1.000][v][cplayer] Set property: log-file="x" -> 1
[   1.250][v][cplayer] playback restart complete @ 60.000000, audio=syncing, video=playing
[   2.500][v][cplayer] first video frame after restart shown
""", setAt: Duration.zero);

    expect(trace.facts, contains(('Bild sichtbar nach', '250 ms')));
  });

  test('a Dolby output is heard later than it is started, and the report says so', () {
    final trace = PlaybackStartTrace.instance;
    trace.begin('Start', clock: Stopwatch()..start());
    trace.finish();
    trace.importPlayerLog(trace.run, """
[   1.000][v][cplayer] Set property: log-file="x" -> 1
[   1.300][v][cplayer] first video frame after restart shown
[   1.300][v][cplayer] playback restart complete @ 0.000000, audio=syncing, video=playing
[   1.900][v][cplayer] audio joins the video at 0.600000, skipped 192 ms, +2 ms off, to be heard in 450 ms
[   2.900][v][ao/audiotrack] the first audio of a new track was heard after 470 ms, expected 450 ms; the head moved after 480 ms
""", setAt: Duration.zero);

    expect(trace.facts, contains(('Ton bereit nach', '1,35 s')));
    expect(trace.report(heading: 'Test'), contains('1900 ao/audiotrack: the first audio of a new track'));
  });
}
