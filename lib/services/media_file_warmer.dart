import 'dart:async';
import 'dart:io' show InternetAddress, InternetAddressType;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../utils/mkv_cues.dart';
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

  /// The end of a file that is not Matroska, where others keep their index.
  static const int _otherTailBytes = 4 * _mb;

  /// How much playing time from the resume position on is worth having: enough
  /// to fill the audio output while the player connects to the server.
  static const Duration _ahead = Duration(milliseconds: 2500);

  final http.Client client;
  final StartCacheEntry entry;
  final Map<String, String> headers;

  /// For devices short of memory.
  final bool small;

  /// Bytes for [_ahead] at the mean bit rate of the file.
  int _playBytes = 8 * _mb;

  int _playBytesFor(int size, Duration? length) {
    if (length == null || length.inSeconds < 60) return small ? 4 * _mb : 8 * _mb;
    final bytes = size * _ahead.inMilliseconds ~/ length.inMilliseconds;
    return small ? bytes.clamp(3 * _mb, 10 * _mb) : bytes.clamp(4 * _mb, 20 * _mb);
  }

  final Completer<void> _abort = Completer<void>();
  int _bytesRead = 0;

  /// How long the server took to answer each request. The first one includes
  /// connecting; a disk that has to find the place first shows up in the rest.
  final List<Duration> answers = [];
  Duration _receiving = Duration.zero;

  /// Mean speed of what was received, in Mbit/s.
  double? get megabitsPerSecond =>
      _receiving.inMicroseconds < 1000 ? null : _bytesRead * 8 / _receiving.inMicroseconds;

  bool get isCancelled => _abort.isCompleted;
  int get bytesRead => _bytesRead;

  /// Offsets read for the resume position; null when it was left out.
  ({int start, int end})? resumeRange;

  /// Stops the running request at once. What has arrived stays usable.
  void cancel() {
    if (!_abort.isCompleted) _abort.complete();
  }

  /// Reads the header of the file, what lies behind the video and the first
  /// seconds from [position]. A file without a Matroska index has its end read
  /// instead, and no place to resume from: guessing one from the file size
  /// would mostly read the wrong one. [length] is the playing time of the
  /// file. Throws when the server does not play along.
  Future<void> run({Duration position = Duration.zero, Duration? length}) async {
    await _ensure(0, _probeBytes);
    if (isCancelled || entry.size == null) return;
    final size = entry.size!;
    final resuming = position > Duration.zero;
    _playBytes = _playBytesFor(size, length);

    var mkv = MkvHead.parse(_bytes(0, _probeBytes));
    if (mkv == null) {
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
    entry.forgetResumeOutside(found.start, end);
    resumeRange = (start: found.start, end: end);
    await _ensure(found.start, end, resume: true);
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
      final request = http.AbortableRequest('GET', entry.source, abortTrigger: _abort.future)
        ..headers.addAll(headers)
        ..headers['Range'] = 'bytes=$at-${blockEnd - 1}';
      final clock = Stopwatch()..start();
      final response = await client.send(request);
      answers.add(clock.elapsed);
      clock.reset();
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
      await for (final chunk in response.stream) {
        if (isCancelled) break;
        add(chunk is Uint8List ? chunk : Uint8List.fromList(chunk));
        received += chunk.length;
        _bytesRead += chunk.length;
      }
      _receiving += clock.elapsed;
      if (received == 0) return;
      at += received;
    }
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
    return bytes[0] == 10 || (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) || (bytes[0] == 192 && bytes[1] == 168);
  }
  return bytes[0] & 0xfe == 0xfc;
}
