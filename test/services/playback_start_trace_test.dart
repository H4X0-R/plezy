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
}
