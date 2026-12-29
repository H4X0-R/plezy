import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plezy/services/media_file_warmer.dart';
import 'package:plezy/services/start_cache.dart';

import '../test_helpers/mp4_fixtures.dart';

/// Reads an MP4 film of ten minutes and 602 MB, of which only the boxes
/// around the video exist.
void main() {
  const mb = 1024 * 1024;
  const seconds = 600;
  const picture = 40000;
  const apart = 25 * picture + 10000;
  const video = seconds * apart;
  final head = mp4Box('ftyp', [
    u32([0, 0]),
  ]);

  /// Answers with [boxes] at their offsets and zeros in between.
  (MockClient, List<(int, int)>) serve(Map<int, List<int>> boxes, int size) {
    final asked = <(int, int)>[];
    final client = MockClient((request) async {
      final match = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(request.headers['Range']!)!;
      final start = int.parse(match.group(1)!);
      final end = math.min(size, int.parse(match.group(2)!) + 1);
      asked.add((start, end));
      final data = Uint8List(end - start);
      boxes.forEach((offset, bytes) {
        for (var i = math.max(start, offset); i < math.min(end, offset + bytes.length); i++) {
          data[i - start] = bytes[i - offset];
        }
      });
      return http.Response.bytes(data, 206, headers: {'content-range': 'bytes $start-${end - 1}/$size'});
    });
    return (client, asked);
  }

  Future<MediaFileWarmer> warm(http.Client client, StartCacheEntry entry, {int at = 0}) async {
    final warmer = MediaFileWarmer(client: client, entry: entry);
    await warmer.run(
      position: Duration(seconds: at),
      length: const Duration(seconds: seconds),
    );
    return warmer;
  }

  Uint8List mdat() => Uint8List.fromList([
    ...u32([1]),
    ...'mdat'.codeUnits,
    ...u64([video + 16]),
  ]);
  StartCacheEntry open() => StartCacheEntry(Uri.parse('http://10.0.0.1/film.mp4'));

  test('goes on where a connection broke, and gives up in the end', () async {
    const size = 300 * 1024;
    final asked = <String>[];
    http.Client server({required int breaks}) => MockClient.streaming((request, _) async {
      final range = request.headers['Range']!;
      asked.add(range);
      final start = int.parse(RegExp(r'bytes=(\d+)').firstMatch(range)!.group(1)!);
      Stream<List<int>> body() async* {
        if (asked.length > breaks) {
          yield Uint8List(size - start);
          return;
        }
        yield Uint8List(1000);
        throw http.ClientException('Connection closed while receiving data');
      }

      return http.StreamedResponse(body(), 206, headers: {'content-range': 'bytes $start-${size - 1}/$size'});
    });

    var entry = open();
    final warmer = MediaFileWarmer(client: server(breaks: 2), entry: entry);
    await warmer.run();
    expect(asked.take(3), ['bytes=0-524287', 'bytes=1000-${size - 1}', 'bytes=2000-${size - 1}']);
    expect(entry.availableFrom(0), size);
    expect(warmer.breaks, 2);

    asked.clear();
    entry = open();
    await expectLater(
      MediaFileWarmer(client: server(breaks: 99), entry: entry).run(),
      throwsA(isA<http.ClientException>()),
    );
    expect(asked, hasLength(4));
    expect(entry.availableFrom(0), 4000);
  });

  test('finds the index behind the video and the place to resume from', () async {
    final first = head.length + 16;
    final moov = mp4Film(seconds: seconds, offset: first, picture: picture);
    final size = first + video + moov.length;
    final (client, asked) = serve({0: head, head.length: mdat(), first + video: moov}, size);
    final entry = open();
    final warmer = await warm(client, entry, at: 305);
    expect(asked.length, 3);
    expect(entry.availableFrom(first + video), moov.length);
    final key = first + 300 * apart;
    expect(warmer.resumeRange!.start < key && warmer.resumeRange!.start > key - apart, isTrue);
    expect(entry.availableFrom(warmer.resumeRange!.start) >= 5 * apart ~/ 2, isTrue);
    expect(warmer.bytesRead < 6 * mb, isTrue);

    // Watched on: only the new place is read, the old one goes.
    asked.clear();
    await warm(client, entry, at: 400);
    expect(asked.length, 1);
    expect(entry.availableFrom(key), 0);
    expect(entry.availableFrom(first + 400 * apart) > 0, isTrue);
  });

  test('reads the index in front of the video and what follows it', () async {
    final length = mp4Film(seconds: seconds, offset: 0, picture: picture).length;
    final first = head.length + length + 16;
    final moov = mp4Film(seconds: seconds, offset: first, picture: picture);
    final end = mp4Box('uuid', [Uint8List(3000)]);
    final size = first + video + end.length;
    final (client, asked) = serve({0: head, head.length: moov, first - 16: mdat(), first + video: end}, size);
    final entry = open();
    final warmer = await warm(client, entry);
    expect(warmer.resumeRange, isNull);
    expect(entry.availableFrom(first + video), end.length);
    expect(entry.availableFrom(0) >= first + 5 * apart ~/ 2, isTrue);
    expect(asked.length <= 4, isTrue);
  });

  test('reads both ends of a file whose index does not help', () async {
    const size = 100 * mb;
    final moov = mp4Moov([], fragmented: true);
    final (client, _) = serve({
      0: [
        ...head,
        ...moov,
        ...mp4Box('moof', [Uint8List(100)]),
      ],
    }, size);
    final entry = open();
    final warmer = await warm(client, entry, at: 300);
    expect(warmer.resumeRange, isNull);
    expect(entry.availableFrom(0), 4 * mb);
    expect(entry.availableFrom(size - 4 * mb), 4 * mb);
  });
}
