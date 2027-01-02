import 'dart:typed_data';

import 'package:collection/collection.dart';

/// Custom fork: just enough Matroska parsing to find where in the file a
/// playback position lies, using the file's own seek index (Cues).
///
/// Every reader returns null instead of throwing when the data is not a
/// Matroska file, is cut off, or lacks what is asked for.
class MkvHead {
  const MkvHead._({
    required this.segmentStart,
    required this.timestampScale,
    this.cuesOffset,
    this.videoTrack,
    this.firstCluster,
    this.elementOffsets = const [],
    this.isAvc = false,
  });

  static const int _ebml = 0x1A45DFA3;
  static const int _segment = 0x18538067;
  static const int _seekHead = 0x114D9B74;
  static const int _seek = 0x4DBB;
  static const int _seekId = 0x53AB;
  static const int _seekPosition = 0x53AC;
  static const int _info = 0x1549A966;
  static const int _timestampScale = 0x2AD7B1;
  static const int _tracks = 0x1654AE6B;
  static const int _trackEntry = 0xAE;
  static const int _trackNumber = 0xD7;
  static const int _trackType = 0x83;
  static const int _codecId = 0x86;
  static const int _cluster = 0x1F43B675;
  static const int _cues = 0x1C53BB6B;
  static const int _cuePoint = 0xBB;
  static const int _cueTime = 0xB3;
  static const int _cueTrackPositions = 0xB7;
  static const int _cueTrack = 0xF7;
  static const int _cueClusterPosition = 0xF1;
  static const int _cueDuration = 0xB2;

  /// How far before the keyframe mpv looks for a subtitle that is still shown
  /// there (demuxer-mkv-subtitle-preroll-secs-index).
  static const Duration _subtitleReach = Duration(seconds: 10);

  /// What mpv adds to the place it is sent to.
  static const Duration _seekSlack = Duration(milliseconds: 5);

  /// File offset all positions in the index count from.
  final int segmentStart;

  /// Nanoseconds per timestamp unit.
  final int timestampScale;

  /// File offset of the Cues element; null when the file has no index.
  final int? cuesOffset;

  /// File offset of the first Cluster, where the header ends; null when it is
  /// not in the read part.
  final int? firstCluster;

  /// File offsets of everything the SeekHead lists, in no order.
  final List<int> elementOffsets;

  /// Whether the video is H.264. mpv reads its first picture before anything
  /// else.
  final bool isAvc;

  /// Number of the first video track; null when it is not in the read part.
  final int? videoTrack;

  /// Reads the start of a file.
  static MkvHead? parse(Uint8List head) {
    final file = _Reader(head, 0, head.length);
    final ebml = file.next();
    if (ebml == null || ebml.id != _ebml || ebml.end == null) return null;
    file.position = ebml.end!;
    final segment = file.next();
    if (segment == null || segment.id != _segment) return null;

    final segmentStart = segment.start;
    var scale = 1000000;
    int? cuesOffset;
    int? videoTrack;
    int? firstCluster;
    var isAvc = false;
    final elementOffsets = <int>[];
    final children = _Reader(head, segmentStart, head.length);
    while (true) {
      final element = children.next();
      if (element == null) break;
      if (element.id == _cluster) {
        firstCluster = element.headerStart;
        break;
      }
      switch (element.id) {
        case _seekHead:
          for (final seek in _childrenOf(head, element, _seek)) {
            final id = _uintChild(head, seek, _seekId);
            final position = _uintChild(head, seek, _seekPosition);
            if (position == null) continue;
            elementOffsets.add(segmentStart + position);
            if (id == _cues) cuesOffset ??= segmentStart + position;
          }
        case _info:
          scale = _uintChild(head, element, _timestampScale) ?? scale;
        case _tracks:
          for (final track in _childrenOf(head, element, _trackEntry)) {
            if (videoTrack == null && _uintChild(head, track, _trackType) == 1) {
              videoTrack = _uintChild(head, track, _trackNumber);
              isAvc = _textChild(head, track, _codecId)?.startsWith('V_MPEG4/ISO/AVC') ?? false;
            }
          }
        case _cues:
          cuesOffset ??= element.headerStart;
      }
      final end = element.end;
      if (end == null || end >= head.length) break;
      children.position = end;
    }
    if (scale <= 0) return null;
    return MkvHead._(
      segmentStart: segmentStart,
      timestampScale: scale,
      cuesOffset: cuesOffset,
      videoTrack: videoTrack,
      firstCluster: firstCluster,
      elementOffsets: elementOffsets,
      isAvc: isAvc,
    );
  }

  /// Full length of the Cues element [data] starts with, header included.
  static int? cuesLength(Uint8List data) {
    final element = _Reader(data, 0, data.length).next();
    if (element == null || element.id != _cues) return null;
    return element.end;
  }

  /// File offset of the keyframe playback at [position] starts from, and of
  /// the first one past [position] + [ahead] (null near the end of the file).
  ///
  /// [readFrom] is where the player starts reading with a subtitle track on:
  /// one shown across the keyframe began earlier, and in a file whose index
  /// tells how long subtitles last it goes back for that.
  ({int start, int readFrom, int? end})? locate(Uint8List cues, Duration position, {Duration ahead = Duration.zero}) {
    final element = _Reader(cues, 0, cues.length).next();
    if (element == null || element.id != _cues) return null;
    int units(Duration time) => time.inMicroseconds * 1000 ~/ timestampScale;
    final target = units(position + _seekSlack);
    final limit = units(position + ahead);
    final reach = units(_subtitleReach);
    // Keyframes up to the target, and the subtitles with their lengths.
    final keyframes = <({int time, int offset})>[];
    final lasting = <({int time, int until, int offset})>[];
    int? first;
    int? end;
    for (final point in _childrenOf(cues, element, _cuePoint)) {
      final time = _uintChild(cues, point, _cueTime);
      if (time == null) continue;
      int? cluster;
      for (final positions in _childrenOf(cues, point, _cueTrackPositions)) {
        final at = _uintChild(cues, positions, _cueClusterPosition);
        if (at == null) continue;
        if (time <= target && time >= target - 2 * reach) {
          final duration = _uintChild(cues, positions, _cueDuration);
          if (duration != null) lasting.add((time: time, until: time + duration, offset: segmentStart + at));
        }
        if (videoTrack != null && _uintChild(cues, positions, _cueTrack) != videoTrack) continue;
        cluster ??= at;
      }
      if (cluster == null) continue;
      final offset = segmentStart + cluster;
      first ??= offset;
      if (time <= target) {
        keyframes.add((time: time, offset: offset));
      } else if (time > limit && offset > (keyframes.lastOrNull?.offset ?? first)) {
        end = offset;
        break;
      }
    }
    final key = keyframes.lastOrNull;
    final start = key?.offset ?? first;
    if (start == null) return null;
    var readFrom = start;
    if (key != null) {
      final earliest = keyframes.lastWhereOrNull((frame) => frame.time <= key.time - reach)?.offset ?? 0;
      for (final subtitle in lasting) {
        if (subtitle.time <= key.time &&
            subtitle.until > key.time &&
            subtitle.offset >= earliest &&
            subtitle.offset < readFrom) {
          readFrom = subtitle.offset;
        }
      }
    }
    return (start: start, readFrom: readFrom, end: end);
  }

  static Iterable<_Element> _childrenOf(Uint8List data, _Element parent, int id) sync* {
    final parentEnd = parent.end;
    final limit = parentEnd == null || parentEnd > data.length ? data.length : parentEnd;
    final reader = _Reader(data, parent.start, limit);
    while (true) {
      final child = reader.next();
      if (child == null) return;
      if (child.id == id) yield child;
      final end = child.end;
      if (end == null || end > limit) return;
      reader.position = end;
    }
  }

  static String? _textChild(Uint8List data, _Element parent, int id) {
    for (final child in _childrenOf(data, parent, id)) {
      final end = child.end;
      if (end == null || end > data.length) return null;
      return String.fromCharCodes(data, child.start, end);
    }
    return null;
  }

  static int? _uintChild(Uint8List data, _Element parent, int id) {
    for (final child in _childrenOf(data, parent, id)) {
      final end = child.end;
      if (end == null || end > data.length || end - child.start > 8) return null;
      var value = 0;
      for (var i = child.start; i < end; i++) {
        value = (value << 8) | data[i];
      }
      return value;
    }
    return null;
  }
}

class _Element {
  const _Element(this.id, this.headerStart, this.start, this.end);

  final int id;
  final int headerStart;

  /// First byte of the content.
  final int start;

  /// First byte after the content; null when the size is not stated.
  final int? end;
}

class _Reader {
  _Reader(this._data, this.position, this._limit);

  final Uint8List _data;
  final int _limit;
  int position;

  /// The element at [position]; its content may reach past the data.
  _Element? next() {
    final headerStart = position;
    final id = _number(keepMarker: true, maxLength: 4);
    if (id == null) return null;
    final sizeStart = position;
    final size = _number(keepMarker: false, maxLength: 8);
    if (size == null) return null;
    final length = position - sizeStart;
    final unknown = size == (1 << (7 * length)) - 1;
    return _Element(id, headerStart, position, unknown ? null : position + size);
  }

  int? _number({required bool keepMarker, required int maxLength}) {
    if (position < 0 || position >= _limit) return null;
    final first = _data[position];
    var length = 1;
    var marker = 0x80;
    while (length <= maxLength && first & marker == 0) {
      length++;
      marker >>= 1;
    }
    if (length > maxLength || position + length > _limit) return null;
    var value = keepMarker ? first : first & (marker - 1);
    for (var i = 1; i < length; i++) {
      value = (value << 8) | _data[position + i];
    }
    position += length;
    return value;
  }
}
