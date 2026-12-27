import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/utils/mp4_index.dart';

import '../test_helpers/mp4_fixtures.dart';

void main() {
  group('Mp4Box', () {
    test('walks a file from box to box', () {
      final file = Uint8List.fromList([
        ...mp4Box('ftyp', [
          u32([1, 2, 3]),
        ]),
        ...mp4Box('mdat', [Uint8List(1000)], wide: true),
        ...mp4Box('moov', [Uint8List(40)]),
      ]);
      expect(Mp4Box.startsFile(file), isTrue);
      final found = <(int, int, int, int)>[];
      for (var at = 0; at < file.length;) {
        final box = Mp4Box.read(Uint8List.sublistView(file, at), offset: at, fileSize: file.length)!;
        found.add((box.type, box.headerStart, box.start, box.end));
        at = box.end;
      }
      expect(found, [(Mp4Box.ftyp, 0, 8, 20), (Mp4Box.mdat, 20, 36, 1036), (Mp4Box.moov, 1036, 1044, 1084)]);
    });

    test('knows the place behind a video of many gigabytes', () {
      const size = 60 * 1024 * 1024 * 1024;
      final header = Uint8List.fromList([
        ...u32([1]),
        ...'mdat'.codeUnits,
        ...u64([size]),
      ]);
      final box = Mp4Box.read(header, offset: 40, fileSize: size + 5000)!;
      expect(box.end, 40 + size);
      expect(box.length, size);
    });

    test('ends the last box with the file', () {
      final open = Uint8List.fromList([
        ...u32([0]),
        ...'mdat'.codeUnits,
      ]);
      expect(Mp4Box.read(open, offset: 100, fileSize: 900)!.end, 900);
      final cut = Uint8List.fromList([
        ...u32([5000]),
        ...'mdat'.codeUnits,
      ]);
      expect(Mp4Box.read(cut, offset: 100, fileSize: 900)!.end, 900);
    });

    test('takes nothing that is no box', () {
      Mp4Box? read(List<int> bytes) => Mp4Box.read(Uint8List.fromList(bytes), offset: 0, fileSize: 1 << 20);
      expect(read([]), isNull);
      expect(read([0, 0, 0, 20, 0x66]), isNull);
      expect(
        read([
          ...u32([7]),
          ...'free'.codeUnits,
        ]),
        isNull,
      );
      expect(
        read([
          ...u32([1]),
          ...'mdat'.codeUnits,
          0,
          0,
        ]),
        isNull,
      );
      expect(
        read([
          ...u32([1]),
          ...'mdat'.codeUnits,
          ...u64([-5]),
        ]),
        isNull,
      );
      expect(Mp4Box.startsFile(Uint8List.fromList([0x1A, 0x45, 0xDF, 0xA3, ...List.filled(20, 0)])), isFalse);
    });
  });

  group('Mp4Index', () {
    const piece = 35000;

    test('begins with the keyframe before the position', () {
      final index = Mp4Index.parse(mp4Film(seconds: 60, offset: 500))!;
      expect(index.readOnOpening, isEmpty);
      // The sound is looked up a little before the picture, in the piece before.
      final parts = index.locate(const Duration(seconds: 27), ahead: const Duration(seconds: 2))!;
      expect(parts.length, 1);
      expect(parts.single.start, 500 + 19 * piece + 25000 + 40 * 100);
      expect(parts.single.end, 500 + 22 * piece + 30000 + 100);
    });

    test('begins with the first samples', () {
      final index = Mp4Index.parse(mp4Film(seconds: 60, offset: 500))!;
      expect(index.locate(Duration.zero), [(start: 500, end: 500 + 30000 + 100)]);
    });

    test('ends with the film', () {
      final index = Mp4Index.parse(mp4Film(seconds: 60, offset: 500))!;
      final parts = index.locate(const Duration(seconds: 90), ahead: const Duration(minutes: 1))!;
      expect(parts.single.end, 500 + 60 * piece);
    });

    test('reads offsets of 64 bits', () {
      const far = 9 * 1024 * 1024 * 1024;
      final index = Mp4Index.parse(mp4Film(seconds: 60, offset: far, wideOffsets: true))!;
      expect(index.locate(Duration.zero)!.single.start, far);
    });

    test('names sound that lies elsewhere on its own', () {
      Uint8List track(String handler, List<int> chunks) => mp4Track(
        handler: handler,
        timescale: 1000,
        times: [100, 100],
        sizes: List.filled(100, 10),
        chunks: chunks,
        runs: [1, 100],
      );
      final index = Mp4Index.parse(
        mp4Moov([
          track('soun', [9000000]),
          track('vide', [5000000]),
        ]),
      )!;
      final parts = index.locate(const Duration(seconds: 5), ahead: const Duration(seconds: 1));
      expect(parts, [(start: 5000500, end: 5000610), (start: 9000480, end: 9000610)]);
    });

    test('names chapter titles and the last subtitle line', () {
      Uint8List text(int id, String handler, List<int> chunks) => mp4Track(
        id: id,
        handler: handler,
        timescale: 1,
        times: [3, 20],
        sizes: [30, 40, 50],
        chunks: chunks,
        runs: [1, 1],
      );
      const base = 10000000;
      final index = Mp4Index.parse(
        mp4Film(
          seconds: 60,
          offset: base,
          step: 1000000,
          chapterTrack: 8,
          more: [
            text(7, 'sbtl', [base + 500000, base + 20500000, base + 40500000]),
            text(8, 'text', [1000, 2000, 5000000]),
          ],
        ),
      )!;
      expect(index.readOnOpening, [(start: 1000, end: 2040), (start: 5000000, end: 5000050)]);
      final parts = index.locate(const Duration(seconds: 35))!;
      expect(parts, [
        (start: base + 29025000 + 4000, end: base + 30030100),
        (start: base + 20500000, end: base + 20500040),
      ]);
    });

    test('starts anywhere without a list of keyframes', () {
      final index = Mp4Index.parse(
        mp4Moov([
          mp4Track(
            handler: 'vide',
            timescale: 10,
            times: [100, 1],
            sizes: List.filled(100, 0),
            fixedSize: 7,
            chunks: [1000],
            runs: [1, 100],
          ),
        ]),
      )!;
      expect(index.locate(const Duration(milliseconds: 5050)), [(start: 1350, end: 1357)]);
    });

    test('follows the edit list', () {
      Mp4Index film(List<int> edits) => Mp4Index.parse(
        mp4Moov([
          mp4Track(
            handler: 'vide',
            timescale: 100,
            times: [100, 10],
            sizes: List.filled(100, 1),
            chunks: [0],
            runs: [1, 100],
            // The picture comes 20 later than it is decoded.
            delays: [100, 20],
            edits: edits,
          ),
        ]),
      )!;
      int startAt(Mp4Index index, int ms) => index.locate(Duration(milliseconds: ms))!.single.start;
      final usual = film([10000, 20]);
      expect(startAt(usual, 5000), 50);
      expect(startAt(usual, 4999), 49);
      // Two seconds of nothing first.
      final late = film([2000, -1, 10000, 20]);
      expect(startAt(late, 1000), 0);
      expect(startAt(late, 5000), 30);
      // Cut three seconds in.
      expect(startAt(film([7000, 320]), 5000), 80);
    });

    test('reads the long form of the headers', () {
      final index = Mp4Index.parse(
        mp4Moov([
          mp4Track(
            handler: 'vide',
            timescale: 10,
            times: [100, 1],
            sizes: List.filled(100, 2),
            chunks: [0],
            runs: [1, 100],
            longDates: true,
          ),
        ]),
      )!;
      expect(index.locate(const Duration(seconds: 5))!.single.start, 100);
    });

    test('agrees with samples written out one by one', () {
      final random = math.Random(3);
      for (var round = 0; round < 200; round++) {
        final count = 1 + random.nextInt(300);
        final sizes = [for (var i = 0; i < count; i++) random.nextInt(500)];
        final starts = <int>[];
        final times = <int>[];
        for (var time = 0, left = count; left > 0;) {
          final run = math.min(left, 1 + random.nextInt(40));
          final length = random.nextInt(50);
          times.addAll([run, length]);
          for (var i = 0; i < run; i++, time += length) {
            starts.add(time);
          }
          left -= run;
        }
        final offsets = <int>[];
        final chunks = <int>[];
        final runs = <int>[];
        for (var at = 100, chunk = 1; offsets.length < count; chunk++) {
          final perChunk = math.min(count - offsets.length, 1 + random.nextInt(4));
          if (runs.isEmpty || runs.last != perChunk) runs.addAll([chunk, perChunk]);
          chunks.add(at += random.nextInt(1000));
          for (var i = 0; i < perChunk; i++) {
            at += sizes[offsets.length];
            offsets.add(at - sizes[offsets.length]);
          }
        }
        final syncs = [
          for (var i = 0; i < count; i++)
            if (i == 0 || random.nextInt(9) == 0) i,
        ];
        final index = Mp4Index.parse(
          mp4Moov([
            mp4Track(
              handler: 'vide',
              timescale: 1000,
              times: times,
              sizes: sizes,
              chunks: chunks,
              runs: runs,
              syncs: [for (final sync in syncs) sync + 1],
              wideOffsets: round.isOdd,
            ),
          ]),
        )!;
        for (var i = 0; i < 20; i++) {
          final position = random.nextInt(starts.last + 100);
          final ahead = random.nextInt(500);
          final sample = position == 0 ? 0 : starts.lastIndexWhere((start) => start <= position);
          final key = syncs.lastWhere((sync) => sync <= sample);
          final until = starts[key] + ahead;
          final last = until == 0 ? 0 : starts.lastIndexWhere((start) => start <= until);
          final parts = index.locate(
            Duration(milliseconds: position),
            ahead: Duration(milliseconds: ahead),
          );
          expect(parts, [(start: offsets[key], end: offsets[math.max(key, last)] + sizes[math.max(key, last)])]);
        }
      }
    });

    test('copes with a film of three hours', () {
      const hours = 3 * 3600;
      final moov = mp4Film(seconds: hours, offset: 1 << 24, picture: 40000, wideOffsets: true);
      final clock = Stopwatch()..start();
      final index = Mp4Index.parse(moov)!;
      final parts = index.locate(const Duration(hours: 2, minutes: 59), ahead: const Duration(seconds: 2))!;
      expect(clock.elapsedMilliseconds < 200, isTrue, reason: '${clock.elapsedMilliseconds} ms');
      const apart = 25 * 40000 + 10000;
      expect(parts.single.end, (1 << 24) + (hours - 58) * apart + 1000000 + 5000 + 100);
    });

    test('leaves files made of fragments alone', () {
      expect(Mp4Index.parse(mp4Moov([], fragmented: true)), isNull);
      final track = mp4Track(handler: 'vide', timescale: 1000, times: [], sizes: [], chunks: [], runs: []);
      expect(Mp4Index.parse(mp4Moov([track])), isNull);
      expect(Mp4Index.parse(mp4Moov([track], fragmented: true)), isNull);
    });

    test('has no index without a picture', () {
      final sound = mp4Track(handler: 'soun', timescale: 10, times: [9, 1], sizes: [9], chunks: [0], runs: [1, 1]);
      expect(Mp4Index.parse(mp4Moov([sound])), isNull);
      expect(Mp4Index.parse(mp4Box('free', [Uint8List(500)])), isNull);
    });

    test('never throws on what is cut off or broken', () {
      final moov = mp4Film(
        seconds: 12,
        offset: 500,
        chapterTrack: 3,
        more: [
          mp4Track(
            id: 9,
            handler: 'sbtl',
            timescale: 1,
            times: [2, 5],
            sizes: [3, 4],
            chunks: [100, 200],
            runs: [1, 1],
            delays: [2, 1],
            edits: [1000, -1, 5000, 1],
          ),
        ],
      );
      for (var length = 0; length < moov.length; length += 1 + length ~/ 100) {
        expect(Mp4Index.parse(Uint8List.sublistView(moov, 0, length)), isNull);
      }
      final random = math.Random(5);
      const values = [0, 1, 7, 8, 0x7F, 0x80, 0xFF];
      for (var round = 0; round < 3000; round++) {
        final broken = Uint8List.fromList(moov);
        for (var i = 0; i <= round % 6; i++) {
          final at = random.nextInt(broken.length - 4);
          broken.fillRange(at, at + 1 + random.nextInt(4), values[random.nextInt(values.length)]);
        }
        final index = Mp4Index.parse(broken);
        for (final part in [
          ...?index?.readOnOpening,
          ...?index?.locate(Duration(milliseconds: random.nextInt(15000)), ahead: const Duration(seconds: 2)),
        ]) {
          expect(part.start >= 0 && part.end >= part.start, isTrue, reason: '$part');
        }
      }
    });
  });
}
