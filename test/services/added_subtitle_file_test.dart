import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/exceptions/media_server_exceptions.dart';
import 'package:plezy/media/media_source_info.dart';
import 'package:plezy/services/added_subtitle_file.dart';
import 'package:plezy/services/plex_api_cache.dart';

import '../test_helpers/backend_client_fixtures.dart';
import '../test_helpers/io_fakes.dart';

void main() {
  late Directory root;
  late PathProviderPlatform previous;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('added_subtitle_file_test_');
    previous = PathProviderPlatform.instance;
    PathProviderPlatform.instance = FakePathProvider(root);
  });

  tearDown(() async {
    PathProviderPlatform.instance = previous;
    await root.delete(recursive: true);
  });

  Future<String> fetch(int id, String? codec) =>
      AddedSubtitleFile.fetch(streamId: id, codec: codec, download: (path) => File(path).writeAsString('text $id'));

  test('stores the file under its row and format, and drops the earlier one', () async {
    final first = await fetch(8, 'subrip');
    expect(p.basename(first), '8.srt');
    expect(await File(first).readAsString(), 'text 8');

    final second = await fetch(9, 'ass');
    expect(p.basename(second), '9.ass');
    expect(await File(second).readAsString(), 'text 9');
    expect(await File(first).exists(), isFalse);
  });

  test('touches nothing else in the temporary folder', () async {
    final other = File(p.join(root.path, 'temp', 'other.srt'));
    await other.create(recursive: true);
    await fetch(8, 'srt');
    expect(await other.exists(), isTrue);
  });

  test('passes on a failed download', () async {
    await expectLater(
      AddedSubtitleFile.fetch(streamId: 8, codec: 'srt', download: (_) async => throw const HttpException('gone')),
      throwsA(isA<HttpException>()),
    );
  });

  group('from Plex', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      PlexApiCache.initialize(db);
    });

    tearDown(() => db.close());

    final row = MediaSubtitleTrack(
      id: 22841,
      codec: 'srt',
      languageCode: 'deu',
      displayTitle: 'Deutsch (SRT External)',
      selected: true,
      forced: false,
      key: '/library/streams/22841',
    );

    test('the row leads to its file', () async {
      final asked = <Uri>[];
      final client = testPlexClient(
        handler: (request) async {
          asked.add(request.url);
          return http.Response('1\n00:00:01,000 --> 00:00:02,000\nHallo\n', 200);
        },
      );
      addTearDown(client.close);

      final sidecar = client.externalSubtitleSidecar(row)!;
      expect(sidecar.sourceStreamId, 22841);
      expect(sidecar.track.title, 'Deutsch (SRT External)');
      expect(sidecar.track.language, 'deu');

      final file = await AddedSubtitleFile.fetch(
        streamId: row.id,
        codec: row.codec,
        download: (path) => client.downloadExternalSubtitle(sidecar.track.uri!, path),
      );
      expect(asked.single.toString(), sidecar.track.uri);
      expect(asked.single.path, '/library/streams/22841.srt');
      expect(await File(file).readAsString(), contains('Hallo'));
    });

    test('a refusal leaves no file behind', () async {
      final client = testPlexClient(handler: (_) async => http.Response('not found', 404));
      addTearDown(client.close);
      late String wanted;
      await expectLater(
        AddedSubtitleFile.fetch(
          streamId: row.id,
          codec: row.codec,
          download: (path) =>
              client.downloadExternalSubtitle(client.externalSubtitleSidecar(row)!.track.uri!, wanted = path),
        ),
        throwsA(isA<MediaServerHttpException>()),
      );
      expect(await File(wanted).exists(), isFalse);
    });

    test('an embedded subtitle has none', () {
      final client = testPlexClient();
      addTearDown(client.close);
      final embedded = MediaSubtitleTrack(id: 3, codec: 'pgs', selected: false, forced: false);
      expect(client.externalSubtitleSidecar(embedded), isNull);
    });
  });
}
