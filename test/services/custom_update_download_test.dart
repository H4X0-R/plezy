import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/services/custom_update_download.dart';

void main() {
  late Directory dir;
  late HttpServer server;
  late int requests;
  final bytes = List<int>.generate(50000, (i) => i % 251);
  final sum = sha256.convert(bytes).toString();

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('plezy_update');
    requests = 0;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) {
      requests++;
      request.response
        ..add(bytes)
        ..close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
    await dir.delete(recursive: true);
  });

  CustomUpdateDownload job(int build, {String? checksum, Future<String?> Function(String)? fast}) =>
      CustomUpdateDownload(
        url: Uri.parse('http://127.0.0.1:${server.port}/PlezyCustom-TV.apk'),
        directory: dir,
        serverFile: 'PlezyCustom-TV.apk',
        build: build,
        sha256Hex: checksum ?? sum,
        expectedSize: bytes.length,
        fastSha256: fast,
      );

  List<String> files() => [for (final f in dir.listSync()) f.uri.pathSegments.last]..sort();

  test('a finished download is used again without loading', () async {
    expect(await job(91).isReady(), isFalse);
    final first = await job(91).run();
    expect(first.uri.pathSegments.last, 'PlezyCustom-TV-91.apk');
    expect(await job(91).isReady(), isTrue);
    expect((await job(91).run()).path, first.path);
    expect(requests, 1);
  });

  test('a new build replaces the old download', () async {
    File('${dir.path}/PlezyCustom-TV.apk').writeAsStringSync('from before');
    File('${dir.path}/other.apk').writeAsStringSync('not ours');
    await job(91).run();
    await job(92).run();
    expect(files(), ['PlezyCustom-TV-92.apk', 'PlezyCustom-TV-92.apk.ok', 'other.apk']);
  });

  test('a shortened or changed file is loaded again', () async {
    final file = await job(91).run();
    file.writeAsBytesSync(bytes.sublist(0, 100));
    expect(await job(91).isReady(), isFalse);
    expect((await job(91).run()).lengthSync(), bytes.length);
    expect(await job(91, checksum: 'ab').isReady(), isFalse);
    expect(requests, 2);
  });

  test('a wrong checksum leaves nothing behind', () async {
    await expectLater(job(91, checksum: 'ab').run(), throwsException);
    expect(files(), isEmpty);
  });

  test('the checksum of the system decides, and Dart steps in without one', () async {
    await expectLater(job(91, fast: (_) async => 'ab').run(), throwsException);
    expect(files(), isEmpty);
    final paths = <String>[];
    await job(
      91,
      fast: (path) async {
        paths.add(path);
        return sum.toUpperCase();
      },
    ).run();
    expect(paths.single, endsWith('PlezyCustom-TV-91.apk.part'));
    expect((await job(92, fast: (_) async => throw Exception('missing')).run()).existsSync(), isTrue);
    expect((await job(93, fast: (_) async => null).run()).existsSync(), isTrue);
    await expectLater(job(94, checksum: 'ab', fast: (_) async => null).run(), throwsException);
  });

  test('once installed, the download is removed', () async {
    await job(91).run();
    await job(91).cleanUp(all: true);
    expect(files(), isEmpty);
  });
}
