import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/screens/settings/fire_tv_settings_screen.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/theme/mono_theme.dart';

import '../../test_helpers/prefs.dart';

/// Custom fork: the page of the TV build.
void main() {
  const channel = MethodChannel('plezy/tv_launcher');

  setUp(() async {
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    await SettingsService.getInstance();
  });

  testWidgets('the picture before the sound can be switched off', (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (_) async => <Object?, Object?>{});
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 1400);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(MaterialApp(theme: monoTheme(MonoPalette.dark), home: const FireTvSettingsScreen()));
    await tester.pumpAndSettle();

    final settings = SettingsService.instance;
    expect(settings.read(SettingsService.pictureBeforeSound), isTrue);
    await tester.tap(find.text('Bild zuerst, Ton dazu'));
    await tester.pumpAndSettle();
    expect(settings.read(SettingsService.pictureBeforeSound), isFalse);
  });
}
