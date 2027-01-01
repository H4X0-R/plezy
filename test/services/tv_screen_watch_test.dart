import 'package:clock/clock.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/screens/video_player/tv_gone_guard.dart';
import 'package:plezy/services/tv_screen_watch.dart';

import '../test_helpers/tv_screen.dart';

/// Custom fork: what the player learns about the TV, and what it makes of it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final watch = TvScreenWatch.instance;
  tearDown(watch.debugReset);

  group('watch', () {
    test('knows nothing where nothing tells', () {
      fakeAsync((async) {
        watch.start();
        async.flushMicrotasks();
        expect(watch.tv.value, isNull);
        expect(watch.describe(), isNull);
        expect(watch.wentDarkSince(clock.now()), isFalse);
      });
    });

    test('takes the state the device has at the start', () {
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('plezy/tv_screen');
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => {'plugged': true, 'listed': true, 'sleptAt': 0, 'sound': 'AC3, E-AC3'},
      );
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      fakeAsync((async) {
        watch.start();
        async.flushMicrotasks();
        expect(watch.tv.value, isTrue);
        expect(watch.describe(), 'erkannt (AC3, E-AC3)');
      });
    });

    test('a device without HDMI is not one whose TV is off', () {
      fakeAsync((async) {
        watch.start();
        tellTvScreen('awake');
        expect(watch.tv.value, isNull);
        expect(watch.goneSince, isNull);
        expect(watch.describe(), startsWith('keine Angabe vom Gerät; zuletzt '));
      });
    });

    test('tells of a picture that was started anew', () {
      fakeAsync((async) {
        watch.start();
        tellTvScreen('pictureRestarted', plugged: true);
        expect(watch.tv.value, isTrue);
        expect(watch.describe(), endsWith('Bildsignal neu gestartet'));
      });
    });

    test('either signal takes the TV away, and both bring it back', () {
      fakeAsync((async) {
        watch.start();
        tellTvScreen('plug', plugged: true);
        expect(watch.tv.value, isTrue);
        tellTvScreen('devices', plugged: true, listed: false);
        expect(watch.tv.value, isFalse);
        expect(watch.goneSince, clock.now());
        tellTvScreen('plug', plugged: false, listed: false);
        tellTvScreen('devices', plugged: false, listed: true);
        expect(watch.tv.value, isFalse);
        tellTvScreen('plug', plugged: true, listed: true);
        expect(watch.tv.value, isTrue);
        expect(watch.goneSince, isNull);
      });
    });

    test('tells darkness from a trip out of the app', () {
      fakeAsync((async) {
        watch.start();
        tellTvScreen('plug', plugged: true);
        async.elapse(const Duration(minutes: 1));
        final left = clock.now();
        async.elapse(const Duration(minutes: 1));
        expect(watch.wentDarkSince(left), isFalse);

        // Another picture format.
        tellTvScreen('plug', plugged: false);
        async.elapse(const Duration(seconds: 2));
        tellTvScreen('plug', plugged: true);
        expect(watch.wentDarkSince(left), isFalse);

        tellTvScreen('plug', plugged: false);
        expect(watch.wentDarkSince(left), isTrue);
        async.elapse(const Duration(minutes: 1));
        tellTvScreen('plug', plugged: true);
        expect(watch.wentDarkSince(left), isTrue);

        async.elapse(const Duration(minutes: 1));
        final leftAgain = clock.now();
        expect(watch.wentDarkSince(leftAgain), isFalse);
        // The stick may report its sleep a little before the app goes.
        tellTvScreen('asleep', plugged: true, sleptAt: leftAgain.subtract(const Duration(seconds: 1)));
        expect(watch.wentDarkSince(leftAgain), isTrue);
        expect(watch.wentDarkSince(leftAgain.add(const Duration(minutes: 1))), isFalse);
      });
    });

    test('keeps only the latest events', () {
      fakeAsync((async) {
        watch.start();
        for (var i = 0; i < 20; i++) {
          tellTvScreen('plug', plugged: i.isEven);
        }
        expect(','.allMatches(watch.describe()!), hasLength(11));
      }, initialTime: DateTime(2026, 12, 28, 17, 5, 9));
    });
  });

  group('guard', () {
    late int pauses;
    late List<bool> backs;
    late bool wantsToPlay;
    late bool opening;

    TvGoneGuard guard() => TvGoneGuard(
      watch: watch,
      wantsToPlay: () => wantsToPlay,
      pause: () {
        pauses++;
        wantsToPlay = false;
        return !opening;
      },
      back: ({required resume}) => backs.add(resume),
    );

    setUp(() {
      pauses = 0;
      backs = [];
      wantsToPlay = true;
      opening = false;
    });

    void run(void Function(FakeAsync async, TvGoneGuard guard) body) => fakeAsync((async) {
      watch.start();
      tellTvScreen('plug', plugged: true);
      final it = guard()..attach();
      body(async, it);
      it.dispose();
      expect(async.pendingTimers, isEmpty);
    });

    test('pauses three seconds after the TV is gone', () {
      run((async, guard) {
        tellTvScreen('plug', plugged: false);
        async.elapse(const Duration(milliseconds: 2900));
        expect(pauses, 0);
        async.elapse(const Duration(milliseconds: 200));
        expect(pauses, 1);
        expect(guard.holds, isTrue);
      });
    });

    test('leaves a change of the picture format alone', () {
      run((async, guard) {
        tellTvScreen('plug', plugged: false);
        async.elapse(const Duration(milliseconds: 2500));
        tellTvScreen('plug', plugged: true);
        async.elapse(const Duration(minutes: 1));
        expect(pauses, 0);
        expect(backs, isEmpty);
      });
    });

    test('goes on when the TV is back at once, and not later', () {
      run((async, guard) {
        tellTvScreen('plug', plugged: false);
        async.elapse(const Duration(seconds: 8));
        tellTvScreen('plug', plugged: true);
        expect(backs, [true]);
        expect(guard.holds, isFalse);

        wantsToPlay = true;
        tellTvScreen('plug', plugged: false);
        async.elapse(const Duration(seconds: 30));
        tellTvScreen('plug', plugged: true);
        expect(backs, [true, false]);
      });
    });

    test('does not start what stood still before', () {
      wantsToPlay = false;
      run((async, guard) {
        tellTvScreen('plug', plugged: false);
        async.elapse(const Duration(seconds: 5));
        tellTvScreen('plug', plugged: true);
        expect(backs, [false]);
      });
    });

    test('pauses again while a video is still opening', () {
      opening = true;
      run((async, guard) {
        tellTvScreen('plug', plugged: false);
        async.elapse(const Duration(seconds: 5));
        expect(pauses, 5);
        // The open starts the player.
        guard.played();
        expect(guard.holds, isTrue);
        opening = false;
        async.elapse(const Duration(seconds: 5));
        expect(pauses, 8);
      });
    });

    test('a press of Play is the last word', () {
      run((async, guard) {
        tellTvScreen('plug', plugged: false);
        async.elapse(const Duration(seconds: 10));
        final before = pauses;
        guard.played();
        expect(guard.holds, isFalse);
        async.elapse(const Duration(minutes: 5));
        tellTvScreen('plug', plugged: true);
        expect(pauses, before);
        expect(backs, isEmpty);
      });
    });

    test('counts a TV turned off while the player was being made', () {
      fakeAsync((async) {
        watch.start();
        tellTvScreen('plug', plugged: true);
        tellTvScreen('plug', plugged: false);
        async.elapse(const Duration(seconds: 1));
        final it = guard()..attach();
        async.elapse(const Duration(milliseconds: 1900));
        expect(pauses, 0);
        async.elapse(const Duration(milliseconds: 200));
        expect(pauses, 1);
        it.dispose();
      });
    });

    test('does not touch a video opened long after', () {
      fakeAsync((async) {
        watch.start();
        tellTvScreen('plug', plugged: true);
        tellTvScreen('plug', plugged: false);
        async.elapse(const Duration(minutes: 1));
        final it = guard()..attach();
        async.elapse(const Duration(minutes: 1));
        expect(pauses, 0);
        it.dispose();
      });
    });
  });
}
