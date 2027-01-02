import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/media/media_backend.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/services/found_backgrounds.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/theme/mono_theme.dart';
import 'package:plezy/widgets/media_card.dart';
import 'package:plezy/widgets/optimized_media_image.dart';

import '../test_helpers/media_items.dart';
import '../test_helpers/prefs.dart';

void main() {
  testWidgets('a wide tile shows the found background, a cover stays', (tester) async {
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    await SettingsService.getInstance();
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await tester.runAsync(() async {
      final directory = await Directory.systemTemp.createTemp('plezy_tile');
      await File('${directory.path}/backgrounds.json').writeAsString(
        jsonEncode({
          's:1': ['https://tmdb/good.jpg', now, '/art/bad', 0],
        }),
      );
      FoundBackgrounds.instance.directory = directory;
    });

    final film = testMediaItem(
      id: '1',
      serverId: 's',
      backend: MediaBackend.plex,
      kind: MediaKind.movie,
      title: 'Film',
      thumbPath: '/thumb/1',
      artPath: '/art/bad',
    );
    Future<void> show({required bool wide}) => tester.pumpWidget(
      MaterialApp(
        theme: monoTheme(MonoPalette.dark),
        home: Material(
          child: Center(
            child: MediaCard(
              key: ValueKey(wide),
              item: film,
              width: 300,
              height: 200,
              mixedHubContext: wide,
              episodePosterModeOverride: EpisodePosterMode.episodeThumbnail,
            ),
          ),
        ),
      ),
    );
    String? path() => tester.widget<OptimizedMediaImage>(find.byType(OptimizedMediaImage).first).imagePath;

    await show(wide: true);
    expect(path(), '/art/bad');
    await tester.runAsync(FoundBackgrounds.instance.load);
    await tester.pump();
    expect(path(), 'https://tmdb/good.jpg', reason: 'as soon as it is known');

    await show(wide: false);
    expect(path(), '/thumb/1');
    await tester.pump(const Duration(seconds: 3));
  });
}
