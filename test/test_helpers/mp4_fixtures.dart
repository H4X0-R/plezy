import 'dart:typed_data';

/// Builds the boxes of small MP4 files.

Uint8List u32(Iterable<int> values) {
  final data = ByteData(values.length * 4);
  var at = 0;
  for (final value in values) {
    data.setUint32(at, value & 0xFFFFFFFF);
    at += 4;
  }
  return data.buffer.asUint8List();
}

Uint8List u64(Iterable<int> values) => u32([
  for (final value in values) ...[value >> 32, value],
]);

/// With [wide] the size is written as 64 bits.
Uint8List mp4Box(String type, List<List<int>> content, {bool wide = false}) {
  final length = content.fold(wide ? 16 : 8, (sum, part) => sum + part.length);
  final out = BytesBuilder()
    ..add(u32([if (wide) 1 else length]))
    ..add(type.codeUnits);
  if (wide) out.add(u64([length]));
  content.forEach(out.add);
  return out.takeBytes();
}

Uint8List _table(String type, List<int> rows, int columns) => mp4Box(type, [
  u32([0, rows.length ~/ columns, ...rows]),
]);

/// A track, described the way its tables are: [times] as count and duration,
/// [runs] as first chunk (from 1) and samples per chunk, [delays] as count and
/// offset, [edits] as duration and beginning.
Uint8List mp4Track({
  required String handler,
  required int timescale,
  required List<int> times,
  required List<int> sizes,
  required List<int> chunks,
  required List<int> runs,
  int id = 1,
  int? fixedSize,
  List<int>? syncs,
  List<int>? delays,
  List<int>? edits,
  int? chapterTrack,
  bool wideOffsets = false,
  bool longDates = false,
}) {
  List<int> dated(int field) => longDates ? u32([1 << 24, 0, 0, 0, 0, field, 0, 0]) : u32([0, 0, 0, field, 0, 0]);
  return mp4Box('trak', [
    mp4Box('tkhd', [dated(id)]),
    if (edits != null)
      mp4Box('edts', [
        mp4Box('elst', [
          u32([
            0,
            edits.length ~/ 2,
            for (var i = 0; i < edits.length; i += 2) ...[edits[i], edits[i + 1], 1 << 16],
          ]),
        ]),
      ]),
    if (chapterTrack != null)
      mp4Box('tref', [
        mp4Box('chap', [
          u32([chapterTrack]),
        ]),
      ]),
    mp4Box('mdia', [
      mp4Box('mdhd', [dated(timescale)]),
      mp4Box('hdlr', [
        u32([0, 0]),
        handler.codeUnits,
        u32([0, 0, 0]),
      ]),
      mp4Box('minf', [
        mp4Box('stbl', [
          _table('stts', times, 2),
          if (delays != null) _table('ctts', delays, 2),
          if (syncs != null) _table('stss', syncs, 1),
          _table('stsc', [
            for (var i = 0; i < runs.length; i += 2) ...[runs[i], runs[i + 1], 1],
          ], 3),
          mp4Box('stsz', [
            u32([0, fixedSize ?? 0, sizes.length, if (fixedSize == null) ...sizes]),
          ]),
          if (wideOffsets)
            mp4Box('co64', [
              u32([0, chunks.length]),
              u64(chunks),
            ])
          else
            _table('stco', chunks, 1),
        ]),
      ]),
    ]),
  ]);
}

Uint8List mp4Moov(List<Uint8List> tracks, {bool fragmented = false}) => mp4Box('moov', [
  mp4Box('mvhd', [
    u32([0, 0, 0, 1000, 0, 0]),
  ]),
  ...tracks,
  if (fragmented)
    mp4Box('mvex', [
      mp4Box('trex', [u32(List.filled(6, 0))]),
    ]),
]);

/// The index of [seconds] of film at 25 pictures a second with a keyframe
/// every ten seconds, and two sound tracks. The film is cut into pieces of a
/// second that begin at [offset] and lie [step] bytes apart: 25 pictures of
/// [picture] bytes, then for each sound track 50 pieces of 100 bytes.
Uint8List mp4Film({
  required int seconds,
  required int offset,
  int picture = 1000,
  int? step,
  bool wideOffsets = false,
  List<Uint8List> more = const [],
  int? chapterTrack,
}) {
  final apart = step ?? 25 * picture + 2 * 5000;
  return mp4Moov([
    mp4Track(
      handler: 'vide',
      timescale: 25000,
      times: [seconds * 25, 1000],
      sizes: List.filled(seconds * 25, picture),
      chunks: [for (var i = 0; i < seconds; i++) offset + i * apart],
      runs: [1, 25],
      syncs: [for (var i = 0; i < seconds; i += 10) i * 25 + 1],
      wideOffsets: wideOffsets,
      chapterTrack: chapterTrack,
    ),
    for (var track = 0; track < 2; track++)
      mp4Track(
        id: 2 + track,
        handler: 'soun',
        timescale: 48000,
        times: [seconds * 50, 960],
        sizes: List.filled(seconds * 50, 100),
        chunks: [for (var i = 0; i < seconds; i++) offset + i * apart + 25 * picture + track * 5000],
        runs: [1, 50],
        wideOffsets: wideOffsets,
      ),
    ...more,
  ]);
}
