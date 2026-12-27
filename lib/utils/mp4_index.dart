import 'dart:math' as math;
import 'dart:typed_data';

/// A part of a file, [end] not included.
typedef Mp4Range = ({int start, int end});

/// Custom fork: one box of an MP4/MOV file. At the top level of a file they
/// are walked from one to the next until the index (moov) turns up: before the
/// video, or behind it, where only the size of the video tells the place.
class Mp4Box {
  const Mp4Box._(this.type, this.headerStart, this.start, this.end);

  static const int ftyp = 0x66747970;
  static const int moov = 0x6D6F6F76;
  static const int mdat = 0x6D646174;

  /// A fragment. Files made of these have no index of the whole.
  static const int moof = 0x6D6F6F66;
  static const int _free = 0x66726565;
  static const int _skip = 0x736B6970;
  static const int _wide = 0x77696465;

  /// The longest header a box can have.
  static const int headerBytes = 16;

  final int type;
  final int headerStart;

  /// First byte of the content.
  final int start;

  /// First byte after the box.
  final int end;

  int get length => end - headerStart;

  /// Whether [head] starts a file of this kind. Old MOV files begin with the
  /// video itself.
  static bool startsFile(Uint8List head) {
    final box = _at(ByteData.sublistView(head), 0, head.length, null);
    return box != null && const [ftyp, moov, mdat, _free, _skip, _wide].contains(box.type);
  }

  /// The box at [offset] of a file of [fileSize] bytes, from its [header]. One
  /// that claims to be longer than the file ends with it.
  static Mp4Box? read(Uint8List header, {required int offset, required int fileSize}) {
    final box = _at(ByteData.sublistView(header), 0, header.length, fileSize - offset);
    return box == null ? null : Mp4Box._(box.type, offset, offset + box.start, offset + box.end);
  }

  /// The box at [at], its header within [limit]. [room] is how far it may
  /// reach; without one it may be any size.
  static Mp4Box? _at(ByteData data, int at, int limit, int? room) {
    if (at < 0 || at + 8 > limit) return null;
    final type = data.getUint32(at + 4);
    var size = data.getUint32(at);
    var start = at + 8;
    if (size == 1) {
      if (at + 16 > limit) return null;
      size = data.getInt64(at + 8);
      start = at + 16;
    } else if (size == 0) {
      // Up to the end.
      size = room ?? limit - at;
    }
    if (size < start - at) return null;
    return Mp4Box._(type, at, start, at + (room == null ? size : math.min(size, room)));
  }

  /// What lies directly in this box of [data].
  Iterable<Mp4Box> _children(ByteData data) sync* {
    var at = start;
    while (at < end) {
      final child = _at(data, at, end, null);
      if (child == null || child.end > end || child.end <= at) return;
      yield child;
      at = child.end;
    }
  }

  Mp4Box? _child(ByteData data, int type) {
    for (final child in _children(data)) {
      if (child.type == type) return child;
    }
    return null;
  }
}

/// Custom fork: just enough of the index of an MP4/MOV file to find where in
/// the file a playback position lies.
///
/// [parse] and [locate] return null instead of throwing when the data is
/// something else, is cut off, or lacks what is asked for. The tables stay in
/// the bytes they came in: a film has hundreds of thousands of samples.
class Mp4Index {
  Mp4Index._(this._video, this._sound, this._subtitles, this.readOnOpening);

  static const int _mvhd = 0x6D766864;
  static const int _mvex = 0x6D766578;
  static const int _trak = 0x7472616B;
  static const int _tref = 0x74726566;
  static const int _chap = 0x63686170;

  /// Handlers: what a track holds.
  static const int _vide = 0x76696465;
  static const int _soun = 0x736F756E;
  static const int _tmcd = 0x746D6364;
  static const List<int> _texts = [0x7362746C, 0x73756274, 0x73756270, 0x74657874, 0x636C6370];

  /// Parts closer together than this are read as one.
  static const int _smallGap = 256 * 1024;

  /// Sound is looked up a little before the picture, which the player does too.
  static const int _soundBeforeMs = 200;
  static const int _maxChapters = 200;
  static const int _maxLines = 20;
  static const int _maxRanges = 16;

  final _Track _video;

  /// All of them: which one will be played is not known here, and they mostly
  /// lie next to each other anyway.
  final List<_Track> _sound;
  final List<_Track> _subtitles;

  /// What the player reads out of the video part while it opens the file, in
  /// file order: chapter titles are samples of a track of their own, and so is
  /// the time code.
  final List<Mp4Range> readOnOpening;

  /// Reads a whole moov box, header included.
  static Mp4Index? parse(Uint8List moov) {
    final data = ByteData.sublistView(moov);
    final box = Mp4Box._at(data, 0, moov.length, null);
    if (box == null || box.type != Mp4Box.moov || box.end > moov.length) return null;
    var movieScale = 0;
    final chapterIds = <int>{};
    final boxes = <Mp4Box>[];
    for (final child in box._children(data)) {
      switch (child.type) {
        case _mvex:
          return null;
        case _mvhd:
          movieScale = _Track.timescaleOf(data, child) ?? 0;
        case _trak:
          boxes.add(child);
          final chapters = child._child(data, _tref)?._child(data, _chap);
          if (chapters == null) continue;
          for (var at = chapters.start; at + 4 <= chapters.end; at += 4) {
            chapterIds.add(data.getUint32(at));
          }
      }
    }
    _Track? video;
    final sound = <_Track>[];
    final subtitles = <_Track>[];
    final opening = <Mp4Range>[];
    for (final trak in boxes) {
      final track = _Track.read(data, trak, movieScale);
      if (track == null) continue;
      final isChapters = chapterIds.contains(track.id);
      if (isChapters || track.handler == _tmcd) {
        final count = isChapters && track.handler != _vide ? math.min(track.samples, _maxChapters) : 1;
        for (var sample = 0; sample < count; sample++) {
          if (track.rangeOf(sample, sample) case final range?) opening.add(range);
        }
      } else if (track.handler == _vide) {
        video ??= track;
      } else if (track.handler == _soun) {
        sound.add(track);
      } else if (_texts.contains(track.handler)) {
        subtitles.add(track);
      }
    }
    return video == null ? null : Mp4Index._(video, sound, subtitles, _joined(opening));
  }

  /// What it takes to play for [ahead] from the keyframe at or before
  /// [position]. The part with the picture comes first, mostly the only one:
  /// sound and subtitle lines follow if they lie elsewhere.
  List<Mp4Range>? locate(Duration position, {Duration ahead = Duration.zero}) {
    final key = _video.syncAt(_video.sampleAt(_video.toMedia(position)));
    final time = _video.toPresentation(_video.timeOf(key));
    final from = time - const Duration(milliseconds: _soundBeforeMs);
    final until = time + ahead;
    final picture = _video.rangeOf(key, _video.sampleAt(_video.toMedia(until)));
    if (picture == null) return null;
    final parts = [picture];
    for (final track in _sound) {
      final part = track.rangeOf(track.sampleAt(track.toMedia(from)), track.sampleAt(track.toMedia(until)));
      if (part != null) parts.add(part);
    }
    final played = _joined(parts);
    final main = played.firstWhere((part) => part.start <= picture.start && part.end >= picture.end);
    final rest = played.where((part) => part != main).toList();
    for (final track in _subtitles) {
      // One by one: the last line before the keyframe can lie minutes back.
      final last = track.sampleAt(track.toMedia(until));
      for (var line = math.max(track.sampleAt(track.toMedia(from)), last - _maxLines); line <= last; line++) {
        final part = track.rangeOf(line, line);
        if (part != null && (part.start < main.start || part.end > main.end)) rest.add(part);
      }
    }
    return [main, ..._joined(rest).take(_maxRanges)];
  }

  static List<Mp4Range> _joined(List<Mp4Range> parts) {
    parts.sort((a, b) => a.start.compareTo(b.start));
    final joined = <Mp4Range>[];
    for (final part in parts) {
      if (joined.isNotEmpty && part.start - joined.last.end <= _smallGap) {
        joined.last = (start: joined.last.start, end: math.max(joined.last.end, part.end));
      } else {
        joined.add(part);
      }
    }
    return joined;
  }
}

/// The sample tables of one track. Samples count from 0, times are in units of
/// the track.
class _Track {
  _Track._({
    required this.id,
    required this.handler,
    required this.timescale,
    required this.shift,
    required this.samples,
    required this._times,
    required this._syncs,
    required this._runs,
    required this._chunks,
    required this._sizes,
    required this._fixedSize,
  });

  static const int _tkhd = 0x746B6864;
  static const int _edts = 0x65647473;
  static const int _elst = 0x656C7374;
  static const int _mdia = 0x6D646961;
  static const int _mdhd = 0x6D646864;
  static const int _hdlr = 0x68646C72;
  static const int _minf = 0x6D696E66;
  static const int _stbl = 0x7374626C;
  static const int _stts = 0x73747473;
  static const int _ctts = 0x63747473;
  static const int _stss = 0x73747373;
  static const int _stsc = 0x73747363;
  static const int _stsz = 0x7374737A;
  static const int _stco = 0x7374636F;
  static const int _co64 = 0x636F3634;

  final int id;
  final int handler;
  final int timescale;

  /// Added to a time of the presentation to get the time of the sample.
  final int shift;

  /// How many there are, at least one.
  final int samples;

  final _Table _times;

  /// Null when every sample can be started from.
  final _Table? _syncs;
  final _Table _runs;
  final _Table _chunks;
  final _Table? _sizes;
  final int _fixedSize;

  static _Track? read(ByteData data, Mp4Box trak, int movieScale) {
    final id = _headerField(data, trak._child(data, _tkhd));
    final media = trak._child(data, _mdia);
    if (id == null || media == null) return null;
    final timescale = timescaleOf(data, media._child(data, _mdhd));
    final handler = media._child(data, _hdlr);
    final table = media._child(data, _minf)?._child(data, _stbl);
    if (timescale == null || handler == null || handler.end - handler.start < 12 || table == null) return null;

    final times = _Table.read(data, table._child(data, _stts), 8);
    final runs = _Table.read(data, table._child(data, _stsc), 12);
    final chunks = _Table.read(data, table._child(data, _stco), 4) ?? _Table.read(data, table._child(data, _co64), 8);
    final size = table._child(data, _stsz);
    if (times == null || runs == null || chunks == null || size == null || size.end - size.start < 12) return null;
    final fixedSize = data.getUint32(size.start + 4);
    final sizes = fixedSize == 0 ? _Table.read(data, size, 4, header: 12) : null;
    final samples = sizes?.rows ?? data.getUint32(size.start + 8);
    if (samples == 0 || (fixedSize == 0 && sizes == null)) return null;

    return _Track._(
      id: id,
      handler: data.getUint32(handler.start + 8),
      timescale: timescale,
      shift: _shiftOf(data, trak, table, movieScale, timescale),
      samples: samples,
      times: times,
      syncs: _Table.read(data, table._child(data, _stss), 4),
      runs: runs,
      chunks: chunks,
      sizes: sizes,
      fixedSize: fixedSize,
    );
  }

  /// Units per second, from an mvhd or mdhd box.
  static int? timescaleOf(ByteData data, Mp4Box? box) {
    final scale = _headerField(data, box);
    return scale == null || scale == 0 ? null : scale;
  }

  /// What follows the two dates in tkhd (the track's number), mvhd and mdhd
  /// (the timescale).
  static int? _headerField(ByteData data, Mp4Box? box) {
    if (box == null || box.end - box.start < 24) return null;
    return data.getUint32(box.start + (data.getUint8(box.start) == 1 ? 20 : 12));
  }

  /// Follows the edit list as far as muxers commonly write one: a wait before
  /// the track, then where in it to begin. That beginning makes up for the
  /// delay of the first picture (ctts), which FFmpeg takes out again before it
  /// looks for a keyframe by decoding time.
  static int _shiftOf(ByteData data, Mp4Box trak, Mp4Box table, int movieScale, int timescale) {
    final list = trak._child(data, _edts)?._child(data, _elst);
    if (list == null || list.end - list.start < 8) return 0;
    final long = data.getUint8(list.start) == 1;
    final edits = _Table.read(data, list, long ? 20 : 12);
    if (edits == null) return 0;
    var wait = 0;
    for (var row = 0; row < edits.rows; row++) {
      final at = edits.offsetOf(row);
      final begin = long ? data.getInt64(at + 8) : data.getInt32(at + 4);
      if (begin < 0) {
        final length = long ? data.getInt64(at) : data.getUint32(at);
        if (movieScale > 0) wait += length * timescale ~/ movieScale;
        continue;
      }
      final delays = _Table.read(data, table._child(data, _ctts), 8);
      final delay = delays == null ? 0 : data.getInt32(delays.offsetOf(0) + 4);
      return begin - delay - wait;
    }
    return -wait;
  }

  int toMedia(Duration position) => position.inMicroseconds * timescale ~/ Duration.microsecondsPerSecond + shift;

  Duration toPresentation(int time) =>
      Duration(microseconds: (time - shift) * Duration.microsecondsPerSecond ~/ timescale);

  /// The last sample that starts at or before [time], the first one if none
  /// does.
  int sampleAt(int time) {
    if (time <= 0) return 0;
    var sample = 0;
    var start = 0;
    for (var row = 0; row < _times.rows; row++) {
      final count = _times.at(row, 0);
      final delta = _times.at(row, 1);
      final end = start + count * delta;
      if (time < end) return (sample + (time - start) ~/ delta).clamp(0, samples - 1);
      sample += count;
      start = end;
    }
    return samples - 1;
  }

  int timeOf(int sample) {
    var left = sample;
    var time = 0;
    for (var row = 0; row < _times.rows; row++) {
      final count = _times.at(row, 0);
      final delta = _times.at(row, 1);
      if (left < count) return time + left * delta;
      time += count * delta;
      left -= count;
    }
    return time;
  }

  /// The last keyframe at or before [sample].
  int syncAt(int sample) {
    final syncs = _syncs;
    if (syncs == null) return sample;
    var low = 0;
    var high = syncs.rows;
    while (low < high) {
      final middle = (low + high) >> 1;
      if (syncs.at(middle, 0) - 1 <= sample) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low == 0 ? 0 : math.max(0, syncs.at(low - 1, 0) - 1);
  }

  /// From the start of sample [first] to the end of sample [last].
  Mp4Range? rangeOf(int first, int last) {
    final start = _offsetOf(first);
    final end = last <= first ? start : _offsetOf(last);
    if (start == null || end == null || start < 0) return null;
    // Not in order in the file: the player jumps, and one sample is no reason
    // to read all that lies between.
    if (end < start) return (start: start, end: start + _sizeOf(first));
    return (start: start, end: end + _sizeOf(math.max(first, last)));
  }

  int _sizeOf(int sample) => _sizes?.at(sample, 0) ?? _fixedSize;

  int? _offsetOf(int sample) {
    // Runs of chunks with the same number of samples in each.
    var first = 0;
    for (var row = 0; row < _runs.rows; row++) {
      final chunk = _runs.at(row, 0) - 1;
      final perChunk = _runs.at(row, 1);
      final nextRun = row + 1 < _runs.rows ? _runs.at(row + 1, 0) - 1 : _chunks.rows;
      if (chunk < 0 || nextRun <= chunk || nextRun > _chunks.rows) return null;
      final behind = first + (nextRun - chunk) * perChunk;
      if (sample < behind) {
        final skipped = (sample - first) ~/ perChunk;
        final start = first + skipped * perChunk;
        var offset = _chunks.wide(chunk + skipped);
        final sizes = _sizes;
        if (sizes == null) return offset + (sample - start) * _fixedSize;
        for (var i = start; i < sample; i++) {
          offset += sizes.at(i, 0);
        }
        return offset;
      }
      first = behind;
    }
    return null;
  }
}

/// The rows of a table box, read where they lie.
class _Table {
  _Table._(this._data, this._start, this.rows, this._stride);

  final ByteData _data;
  final int _start;
  final int rows;
  final int _stride;

  /// Null when the box is missing, empty, or shorter than its rows. [header]
  /// is what comes before them; it ends with their number.
  static _Table? read(ByteData data, Mp4Box? box, int stride, {int header = 8}) {
    if (box == null || box.end - box.start < header) return null;
    final rows = data.getUint32(box.start + header - 4);
    if (rows == 0 || header + rows * stride > box.end - box.start) return null;
    return _Table._(data, box.start + header, rows, stride);
  }

  int offsetOf(int row) => _start + row * _stride;

  int at(int row, int column) => _data.getUint32(offsetOf(row) + column * 4);

  /// The first column, as wide as the rows of a stco or co64 box are.
  int wide(int row) => _stride == 8 ? _data.getInt64(offsetOf(row)) : _data.getUint32(offsetOf(row));
}
