import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plezy/services/start_subtitles.dart';

import '../test_helpers/io_fakes.dart';

/// Custom fork: subtitle files fetched before play is pressed.
void main() {
  late Directory root;
  late PathProviderPlatform previous;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('start_subtitles_test_');
    previous = PathProviderPlatform.instance;
    PathProviderPlatform.instance = FakePathProvider(root);
  });
  tearDown(() async {
    PathProviderPlatform.instance = previous;
    await root.delete(recursive: true);
  });

  test('fetches text files once and names their copies', () async {
    final subtitles = StartSubtitles();
    final asked = <String>[];
    Future<void> download(String url, String path) async {
      asked.add(url);
      if (url == 'broken') throw const SocketException('gone');
      await File(path).writeAsString(url == 'empty' ? '' : 'text of $url');
    }

    const files = [
      (url: 'de', codec: 'srt'),
      (url: 'en', codec: 'ass'),
      (url: 'picture', codec: 'vobsub'),
      (url: 'broken', codec: 'srt'),
      (url: 'empty', codec: 'srt'),
    ];
    await subtitles.fetch(files, download: download);
    expect(asked, ['de', 'en', 'broken', 'empty']);

    final copies = subtitles.pathsOf(['de', 'en', 'picture', 'broken', 'empty', 'never']);
    expect(copies.keys, ['de', 'en']);
    expect(await File(copies['de']!).readAsString(), 'text of de');
    expect(copies['de'], endsWith('.srt'));
    expect(copies['en'], endsWith('.ass'));

    asked.clear();
    await subtitles.fetch(files.take(2), download: download);
    expect(asked, isEmpty);

    subtitles.forget(['de']);
    expect(subtitles.pathsOf(['de', 'en']).keys, ['en']);
  });

  test('is there only once it is complete', () async {
    final subtitles = StartSubtitles();
    final rest = Completer<void>();
    final fetching = subtitles.fetch(
      const [(url: 'de', codec: 'srt')],
      download: (_, path) async {
        await File(path).writeAsString('half');
        await rest.future;
      },
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(subtitles.pathOf('de'), isNull);
    rest.complete();
    await fetching;
    expect(subtitles.pathOf('de'), isNotNull);
  });
}
