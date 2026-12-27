import 'dart:async';
import 'dart:io' show InternetAddress, InternetAddressType;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../utils/mkv_cues.dart';

/// Custom fork: reads the parts of a video file that playback needs first and
/// throws them away, so the server has them in memory when play is pressed.
///
/// Only needs package:http, so it can be tried out without the app.
class MediaFileWarmer {
  MediaFileWarmer({required this.client, required this.uri, this.headers = const {}});

  static const int _mb = 1024 * 1024;

  /// One request never asks for more; nothing is collected in memory anyway.
  static const int blockBytes = 4 * _mb;
  static const int headBytes = 8 * _mb;
  static const int headBytesWhenResuming = 2 * _mb;
  static const int tailBytes = 4 * _mb;
  static const int maxResumeBytes = 24 * _mb;

  /// How much playing time past the resume position is worth having.
  static const Duration _resumeAhead = Duration(seconds: 10);

  /// Kept from the start of the file to find the index.
  static const int _keptHeadBytes = 1 * _mb;
  static const int _cuesProbeBytes = 256 * 1024;
  static const int _maxCuesBytes = 8 * _mb;

  final http.Client client;
  final Uri uri;
  final Map<String, String> headers;

  final Completer<void> _abort = Completer<void>();
  int? _fileSize;
  int _bytesRead = 0;

  bool get isCancelled => _abort.isCompleted;
  int get bytesRead => _bytesRead;

  /// Offsets read for the resume position; null when it was left out.
  ({int start, int end})? resumeRange;

  /// Stops the running request at once.
  void cancel() {
    if (!_abort.isCompleted) _abort.complete();
  }

  /// Reads start and end of the file and, for a [position] past the start, the
  /// place playback resumes from. Throws when the server does not play along.
  Future<void> run({Duration position = Duration.zero}) async {
    final resuming = position > Duration.zero;
    final headLength = resuming ? headBytesWhenResuming : headBytes;
    final head = await _read(0, headLength, keep: resuming ? _keptHeadBytes : 0);
    final size = _fileSize;
    if (size == null || isCancelled) return;

    final tailStart = math.max(headLength, size - tailBytes);
    if (tailStart < size) await _read(tailStart, size - tailStart);
    if (!resuming || isCancelled) return;

    final range = await _locate(head, position, size);
    if (range == null || isCancelled) return;
    resumeRange = range;
    await _read(range.start, range.end - range.start);
  }

  /// Where [position] lies according to the file's own index. Null for
  /// anything but a Matroska file with Cues: guessing from the file size would
  /// mostly read the wrong place.
  Future<({int start, int end})?> _locate(Uint8List head, Duration position, int size) async {
    final mkv = MkvHead.parse(head);
    final cuesOffset = mkv?.cuesOffset;
    if (mkv == null || cuesOffset == null || cuesOffset >= size) return null;

    final probeLength = math.min(_cuesProbeBytes, size - cuesOffset);
    var cues = await _read(cuesOffset, probeLength, keep: probeLength);
    final length = MkvHead.cuesLength(cues);
    if (length == null || length > _maxCuesBytes || cuesOffset + length > size) return null;
    if (length > cues.length) {
      final rest = await _read(cuesOffset + cues.length, length - cues.length, keep: length - cues.length);
      cues = (BytesBuilder(copy: false)..add(cues)..add(rest)).takeBytes();
    }

    final found = mkv.locate(cues, position, ahead: _resumeAhead);
    if (found == null || found.start >= size) return null;
    final end = math.min(math.min(found.end ?? size, size), found.start + maxResumeBytes);
    return (start: found.start, end: end);
  }

  /// Reads [length] bytes from [start] block by block and returns the first
  /// [keep] of them.
  Future<Uint8List> _read(int start, int length, {int keep = 0}) async {
    final kept = BytesBuilder();
    var offset = start;
    final end = start + length;
    while (offset < end && !isCancelled) {
      final size = _fileSize;
      if (size != null && offset >= size) break;
      final blockEnd = math.min(offset + blockBytes, size == null ? end : math.min(end, size));
      final request = http.AbortableRequest('GET', uri, abortTrigger: _abort.future)
        ..headers.addAll(headers)
        ..headers['Range'] = 'bytes=$offset-${blockEnd - 1}';
      final response = await client.send(request);
      final range = _contentRange(response.headers['content-range']);
      if (response.statusCode != 206 || range == null || range.start != offset) {
        // Anything else would send the whole file.
        cancel();
        unawaited(response.stream.listen(null, onError: (Object _) {}).cancel());
        throw StateError('Server answered a range request with HTTP ${response.statusCode}');
      }
      _fileSize = range.size;
      var received = 0;
      await for (final chunk in response.stream) {
        if (isCancelled) break;
        received += chunk.length;
        final missing = keep - kept.length;
        if (missing > 0) kept.add(chunk.length <= missing ? chunk : chunk.sublist(0, missing));
      }
      _bytesRead += received;
      if (received == 0) break;
      offset += received;
    }
    return kept.takeBytes();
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
