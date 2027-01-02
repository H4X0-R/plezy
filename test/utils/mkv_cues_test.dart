import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/utils/mkv_cues.dart';

List<int> _id(int id) => [
  for (var shift = 24; shift >= 0; shift -= 8)
    if (id >> shift != 0) (id >> shift) & 0xff,
];
List<int> _element(int id, List<int> content) => [
  ..._id(id),
  0x08,
  for (var shift = 24; shift >= 0; shift -= 8) (content.length >> shift) & 0xff,
  ...content,
];
List<int> _uint(int id, int value) =>
    _element(id, [for (var shift = 24; shift >= 0; shift -= 8) (value >> shift) & 0xff]);

/// One entry of the index; [lasts] is there for subtitles.
List<int> _cue(int ms, int track, int cluster, {int? lasts}) => _element(0xBB, [
  ..._uint(0xB3, ms),
  ..._element(0xB7, [..._uint(0xF7, track), ..._uint(0xF1, cluster), if (lasts != null) ..._uint(0xB2, lasts)]),
]);

/// Where playing starts in a Matroska file, which has to be where mpv starts.
void main() {
  final head = MkvHead.parse(
    Uint8List.fromList([
      ..._element(0x1A45DFA3, [0]),
      ..._element(0x18538067, [
        ..._element(0x1654AE6B, [
          ..._element(0xAE, [..._uint(0xD7, 1), ..._uint(0x83, 1)]),
        ]),
      ]),
    ]),
  )!;
  int at(int cluster) => head.segmentStart + cluster;
  ({int start, int readFrom, int? end})? locate(List<List<int>> cues, int ms) => head.locate(
    Uint8List.fromList(_element(0x1C53BB6B, [for (final cue in cues) ...cue])),
    Duration(milliseconds: ms),
    ahead: const Duration(seconds: 2),
  );
  final frames = [for (var i = 0; i < 20; i++) _cue(i * 5000, 1, i * 1000)];

  test('the keyframe before the place, and the first one far enough behind it', () {
    expect(locate(frames, 12000), (start: at(2000), readFrom: at(2000), end: at(3000)));
    expect(locate(frames, 14000), (start: at(2000), readFrom: at(2000), end: at(4000)));
    // A place a hair before the keyframe counts as that.
    expect(locate(frames, 14997)?.start, at(3000));
  });

  test('a subtitle shown across the keyframe has the player start with it', () {
    List<List<int>> inOrder(int ms, int cluster, int lasts) =>
        List.of(frames)..insert(ms ~/ 5000 + 1, _cue(ms, 3, cluster, lasts: lasts));

    expect(locate(inOrder(38500, 7700, 3000), 42000), (start: at(8000), readFrom: at(7700), end: at(9000)));
    // Gone by then.
    expect(locate(inOrder(38500, 7700, 1000), 42000)?.readFrom, at(8000));
    // Begins after it.
    expect(locate(inOrder(41000, 8200, 1000), 42000)?.readFrom, at(8000));
    // Too long ago: mpv goes back ten seconds.
    expect(locate(inOrder(26000, 5200, 30000), 42000)?.readFrom, at(8000));
    expect(locate(inOrder(31000, 6200, 30000), 42000)?.readFrom, at(6200));
  });
}
