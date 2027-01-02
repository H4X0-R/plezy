import 'dart:async';
import 'dart:io' show InternetAddress, InternetAddressType;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../utils/mkv_cues.dart';
import '../utils/mp4_index.dart';
import 'start_cache.dart';

/// Custom fork: reads the parts of a video file that playback needs first into
/// a [StartCacheEntry], where the player gets them from when play is pressed.
/// What was read before is not read again.
///
/// Only needs package:http, so it can be tried out without the app.
class MediaFileWarmer {
  MediaFileWarmer({required this.client, required this.entry, this.headers = const {}, this.small = false});

  static const int _mb = 1024 * 1024;

  /// One request never asks for more.
  static const int blockBytes = 4 * _mb;

  /// The header of the file, for a start: small, because the places that
  /// matter are found from it.
  static const int _probeBytes = 512 * 1024;
  static const int _maxHeaderBytes = 8 * _mb;
  static const int _avcHeadBytes = 4 * _mb;

  /// Index, chapters and tags behind the video.
  static const int _maxTailBytes = 8 * _mb;
  static const int _maxCuesBytes = 8 * _mb;
  static const int _cuesProbeBytes = 256 * 1024;

  /// The index of an MP4 file: 1 to 10 MB for a film.
  static const int _maxMoovBytes = 16 * _mb;

  /// Read at each box of an MP4 file, the small ones with their content, and
  /// how many of them are looked at.
  static const int _boxProbeBytes = 64 * 1024;
  static const int _maxBoxes = 32;

  /// Chapter titles and the like, a few hundred bytes as a rule.
  static const int _maxOpeningBytes = 8 * _mb;

  /// FFmpeg reads on to a place further back in an MP4 file, instead of
  /// asking for it, when it is no further than this.
  static const int _shortWay = 8 * _mb;

  /// The end of any other file, where most keep their index.
  static const int _otherTailBytes = 4 * _mb;

  /// How much playing time from the resume position on is worth having: enough
  /// to fill the audio output while the player connects to the server.
  static const Duration _ahead = Duration(milliseconds: 2500);

  final http.Client client;
  final StartCacheEntry entry;
  final Map<String, String> headers;

  /// For devices short of memory.
  final bool small;

  int get _maxPlayBytes => small ? 10 * _mb : 20 * _mb;

  /// More than this before the place to play from is not worth having.
  int get _maxSubtitleBytes => small ? 6 * _mb : 16 * _mb;

  /// Bytes for [_ahead] at the mean bit rate of the file.
  int _playBytes = 8 * _mb;

  int _playBytesFor(int size, Duration? length) {
    if (length == null || length.inSeconds < 60) return small ? 4 * _mb : 8 * _mb;
    final bytes = size * _ahead.inMilliseconds ~/ length.inMilliseconds;
    return bytes.clamp((small ? 3 : 4) * _mb, _maxPlayBytes);
  }

  final Completer<void> _abort = Completer<void>();
  int _bytesRead = 0;

  /// While a video plays, the server now and then ends a second connection in
  /// the middle of an answer.
  static const int _maxBreaks = 3;
  static const Duration _afterBreak = Duration(milliseconds: 400);
  int _breaks = 0;

  /// How often reading had to go on over a new connection.
  int get breaks => _breaks;

  /// Whether to go on after [error].
  Future<bool> _goesOnAfter(Object error) async {
    if (isCancelled || error is StateError || _breaks >= _maxBreaks) return false;
    _breaks++;
    await Future.any([Future<void>.delayed(_afterBreak * _breaks), _abort.future]);
    return true;
  }

  /// How long the server took to answer each request. The first one includes
  /// connecting; a disk that has to find the place first shows up in the rest.
  final List<Duration> answers = [];
  Duration _receiving = Duration.zero;

  /// Runs while an answered request has brought no data yet.
  final Stopwatch _waiting = Stopwatch();
  Duration _longestWait = Duration.zero;

  /// The longest time between an answer and its first data, counting the one
  /// going on. A disk that has to wake up shows up here.
  Duration get longestWait => _waiting.elapsed > _longestWait ? _waiting.elapsed : _longestWait;

  /// Mean speed of what was received, in Mbit/s.
  double? get megabitsPerSecond => _receiving.inMicroseconds < 1000 ? null : _bytesRead * 8 / _receiving.inMicroseconds;

  bool get isCancelled => _abort.isCompleted;
  int get bytesRead => _bytesRead;

  /// Offsets read for the resume position; null when it was left out.
  ({int start, int end})? resumeRange;

  /// Stops the running request at once. What has arrived stays usable.
  void cancel() {
    if (!_abort.isCompleted) _abort.complete();
  }

  /// Reads the header of the file, what lies behind the video and the first
  /// seconds from [position]. A file without a Matroska or MP4 index has its
  /// end read instead, and no place to resume from: guessing one from the file
  /// size would mostly read the wrong one. [length] is the playing time of the
  /// file. Throws when the server does not play along.
  Future<void> run({Duration position = Duration.zero, Duration? length}) async {
    await _ensure(0, _probeBytes);
    if (isCancelled || entry.size == null) return;
    final size = entry.size!;
    final resuming = position > Duration.zero;
    _playBytes = _playBytesFor(size, length);

    var mkv = MkvHead.parse(_bytes(0, _probeBytes));
    if (mkv == null) {
      final index = await _readMp4Index(size);
      if (isCancelled || (index != null && await _readMp4(index, position))) return;
      await _ensure(math.max(0, size - _otherTailBytes), size);
      if (!isCancelled) await _ensure(0, resuming ? _avcHeadBytes : _playBytes);
      return;
    }
    if (mkv.firstCluster == null) {
      // Fonts or a cover in the header.
      await _ensure(0, _maxHeaderBytes);
      if (isCancelled) return;
      mkv = MkvHead.parse(_bytes(0, _maxHeaderBytes)) ?? mkv;
    }
    if (resuming && mkv.isAvc) await _ensure(0, _avcHeadBytes);
    if (isCancelled) return;

    final cues = await _readTail(mkv, size);
    if (isCancelled) return;
    if (!resuming) {
      await _ensure(0, (mkv.firstCluster ?? 0) + _playBytes);
      return;
    }
    final found = cues == null ? null : mkv.locate(cues, position, ahead: _ahead);
    if (found == null || found.start >= size) return;
    final end = math.min(math.min(found.end ?? size, size), found.start + _playBytes);
    // With a subtitle on screen there the player starts further back. Once it
    // went to the server for that, it does not come back.
    final start = math.max(found.readFrom, found.start - _maxSubtitleBytes);
    final from = start == found.readFrom ? start : found.start;
    entry.forgetResumeOutside(from, end);
    resumeRange = (start: from, end: end);
    await _ensure(from, end, resume: true);
  }

  /// Reads what the player looks up behind the video and returns the Cues.
  Future<Uint8List?> _readTail(MkvHead mkv, int size) async {
    final behind = (mkv.firstCluster ?? _probeBytes) + 1;
    final offsets = mkv.elementOffsets.where((offset) => offset >= behind && offset < size);
    if (offsets.isNotEmpty) {
      final first = offsets.reduce(math.min);
      if (size - first <= _maxTailBytes) await _ensure(first, size);
    }
    final start = mkv.cuesOffset;
    if (isCancelled || start == null || start >= size) return null;
    await _ensure(start, math.min(start + _cuesProbeBytes, size));
    if (isCancelled) return null;
    final length = MkvHead.cuesLength(_bytes(start, math.min(start + _cuesProbeBytes, size)));
    if (length == null || length > _maxCuesBytes || start + length > size) return null;
    await _ensure(start, start + length);
    final cues = _bytes(start, start + length);
    return cues.length < length ? null : cues;
  }

  /// Goes through an MP4 file from box to box like the player, which wants to
  /// see what follows the video even when it has the index already.
  Future<Mp4Index?> _readMp4Index(int size) async {
    if (!Mp4Box.startsFile(_bytes(0, Mp4Box.headerBytes))) return null;
    Mp4Index? index;
    var at = 0;
    var behindVideo = false;
    for (var i = 0; i < _maxBoxes && at < size; i++) {
      // Behind the video follows the index, or little: one request for all.
      await _ensure(at, behindVideo && size - at <= _maxMoovBytes ? size : math.min(at + _boxProbeBytes, size));
      if (isCancelled) return null;
      final box = Mp4Box.read(_bytes(at, at + Mp4Box.headerBytes), offset: at, fileSize: size);
      if (box == null) break;
      if (box.type == Mp4Box.moof) return null;
      if (box.type == Mp4Box.moov) {
        if (box.length > _maxMoovBytes) return null;
        // With what the player reads next, for a request less.
        await _ensure(at, math.min(box.end + _boxProbeBytes, size));
        if (isCancelled) return null;
        index = Mp4Index.parse(_bytes(at, box.end));
        if (index == null) return null;
      }
      behindVideo = box.type == Mp4Box.mdat;
      at = box.end;
    }
    return index;
  }

  /// Reads what playing from [position] takes. False when the index does not
  /// tell.
  Future<bool> _readMp4(Mp4Index index, Duration position) async {
    final parts = index.locate(position, ahead: _ahead);
    if (parts == null) return false;
    var left = _maxOpeningBytes;
    for (final part in index.readOnOpening) {
      left -= part.end - part.start;
      if (left < 0) break;
      await _ensure(part.start, part.end);
    }
    if (isCancelled) return true;
    final resuming = position > Duration.zero;
    final picture = parts.first;
    final head = entry.availableFrom(0);
    final start = picture.start > head && picture.start - head <= _shortWay ? head : picture.start;
    // More where the film is denser than on average.
    final end = picture.end.clamp(picture.start + _playBytes, picture.start + _maxPlayBytes);
    if (resuming) {
      entry.forgetResumeOutside(
        parts.fold(start, (first, part) => math.min(first, part.start)),
        parts.fold(end, (last, part) => math.max(last, part.end)),
      );
      resumeRange = (start: start, end: end);
    }
    await _ensure(start, end, resume: resuming);
    for (final part in parts.skip(1)) {
      final near = part.end < start && start - part.end <= _shortWay;
      await _ensure(part.start, near ? start : math.min(part.end, part.start + _maxPlayBytes), resume: resuming);
    }
    return true;
  }

  Uint8List _bytes(int start, int end) {
    final builder = BytesBuilder(copy: false);
    entry.read(start, math.min(entry.availableFrom(start), end - start)).forEach(builder.add);
    return builder.takeBytes();
  }

  /// Reads what is still missing between [start] and [end], block by block.
  Future<void> _ensure(int start, int end, {bool resume = false}) async {
    var at = start + entry.availableFrom(start);
    while (at < end && !isCancelled) {
      final size = entry.size;
      if (size != null && at >= size) return;
      final blockEnd = math.min(at + blockBytes, size == null ? end : math.min(end, size));
      entry.readingStretch(start, size == null ? end : math.min(end, size));
      final request = http.AbortableRequest('GET', entry.source, abortTrigger: _abort.future)
        ..headers.addAll(headers)
        ..headers['Range'] = 'bytes=$at-${blockEnd - 1}';
      final clock = Stopwatch()..start();
      final http.StreamedResponse response;
      try {
        response = await client.send(request);
      } catch (e) {
        if (await _goesOnAfter(e)) continue;
        rethrow;
      }
      answers.add(clock.elapsed);
      clock.reset();
      _waiting
        ..reset()
        ..start();
      final range = _contentRange(response.headers['content-range']);
      if (response.statusCode != 206 || range == null || range.start != at) {
        // Anything else would send the whole file.
        cancel();
        unawaited(response.stream.listen(null, onError: (Object _) {}).cancel());
        throw StateError('Server answered a range request with HTTP ${response.statusCode}');
      }
      entry
        ..size = range.size
        ..contentType ??= response.headers['content-type'];
      final add = entry.pieceAt(at, resume: resume);
      var received = 0;
      var broken = false;
      try {
        await for (final chunk in response.stream) {
          if (isCancelled) break;
          if (received == 0) _endWait();
          add(chunk is Uint8List ? chunk : Uint8List.fromList(chunk));
          received += chunk.length;
          _bytesRead += chunk.length;
        }
      } catch (e) {
        _endWait();
        if (!await _goesOnAfter(e)) rethrow;
        broken = true;
      }
      _endWait();
      if (!broken) _receiving += clock.elapsed;
      if (received == 0 && !broken) return;
      at += received;
    }
  }

  void _endWait() {
    _longestWait = longestWait;
    _waiting
      ..stop()
      ..reset();
  }

  static ({int start, int size})? _contentRange(String? value) {
    final match = value == null ? null : RegExp(r'^bytes (\d+)-\d+/(\d+)$').firstMatch(value.trim());
    if (match == null) return null;
    final start = int.tryParse(match.group(1)!);
    final size = int.tryParse(match.group(2)!);
    return start == null || size == null ? null : (start: start, size: size);
  }
}

/// Whether [host] is a server in the home network: a private address, a
/// `10-1-1-3.<hash>.plex.direct` name for one, or a name only a home router
/// knows.
bool isHomeNetworkHost(String host) {
  var name = host.toLowerCase();
  if (name.startsWith('[') && name.endsWith(']')) name = name.substring(1, name.length - 1);
  if (name.endsWith('.plex.direct')) {
    final label = name.split('.').first;
    final address =
        InternetAddress.tryParse(label.replaceAll('-', '.')) ?? InternetAddress.tryParse(label.replaceAll('-', ':'));
    return address != null && _isPrivate(address);
  }
  final address = InternetAddress.tryParse(name);
  if (address != null) return _isPrivate(address);
  if (name.isEmpty) return false;
  return !name.contains('.') || const ['.local', '.lan', '.home.arpa', '.internal', '.fritz.box'].any(name.endsWith);
}

bool _isPrivate(InternetAddress address) {
  final bytes = address.rawAddress;
  if (address.isLoopback || address.isLinkLocal) return true;
  if (address.type == InternetAddressType.IPv4) {
    return bytes[0] == 10 ||
        (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
        (bytes[0] == 192 && bytes[1] == 168);
  }
  return bytes[0] & 0xfe == 0xfc;
}
