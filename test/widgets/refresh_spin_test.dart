import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:plezy/focus/focusable_action_bar.dart';
import 'package:plezy/focus/input_mode_tracker.dart';
import 'package:plezy/services/custom_updater.dart';
import 'package:plezy/widgets/refresh_spin.dart';

/// Custom fork: the refresh icon turns while a page reloads.
void main() {
  late RefreshSpin spin;
  setUp(() => spin = RefreshSpin());

  double turns(WidgetTester tester) => tester
      .widget<RotationTransition>(
        find.descendant(of: find.byType(RefreshSpinIcon), matching: find.byType(RotationTransition)),
      )
      .turns
      .value;

  test('every reload by hand also looks for a new build', () async {
    var checks = 0;
    CustomUpdater.debugOnRefresh = () => checks++;
    addTearDown(() => CustomUpdater.debugOnRefresh = null);
    await spin.run(() async {});
    await spin.run(() async {});
    expect(checks, 2);
  });

  testWidgets('turns as long as it takes and ends on a full turn', (tester) async {
    final loaded = Completer<void>();
    await tester.pumpWidget(
      MaterialApp(
        home: InputModeTracker(
          child: Scaffold(
            body: FocusableActionBar(
              actions: [FocusableAction(refreshSpin: spin, onPressed: () => unawaited(spin.run(() => loaded.future)))],
            ),
          ),
        ),
      ),
    );
    expect(find.byIcon(Symbols.refresh_rounded), findsOneWidget);
    expect(turns(tester), 0);

    await tester.tap(find.byType(IconButton));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(turns(tester), closeTo(0.5, 0.01));
    await tester.pump(const Duration(milliseconds: 410));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(turns(tester), closeTo(0.25, 0.01), reason: 'the second turn');

    loaded.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(turns(tester), closeTo(0.5, 0.01), reason: 'not cut short');
    await tester.pumpAndSettle();
    expect(turns(tester), 0);
  });

  testWidgets('a reload that is done at once still shows one turn, in the menu icon too', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: RefreshSpinIcon(spin: spin, idle: Symbols.more_vert_rounded),
        ),
      ),
    );
    expect(find.byIcon(Symbols.more_vert_rounded), findsOneWidget);

    await spin.run(() async {});
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byIcon(Symbols.refresh_rounded), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.byIcon(Symbols.more_vert_rounded), findsOneWidget);
  });

  testWidgets('ends after a failure, and a page closed meanwhile does not matter', (tester) async {
    await tester.pumpWidget(MaterialApp(home: RefreshSpinIcon(spin: spin)));
    await expectLater(spin.run(() async => throw StateError('no answer')), throwsStateError);
    expect(spin.value, isFalse);
    await tester.pumpAndSettle();

    final loaded = Completer<void>();
    final running = spin.run(() => loaded.future);
    await tester.pumpWidget(const SizedBox());
    spin.dispose();
    loaded.complete();
    await running;
  });
}
