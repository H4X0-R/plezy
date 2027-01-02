import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../utils/app_logger.dart';
import '../widgets/custom_update_progress_dialog.dart';

class CustomUpdateCancelled implements Exception {
  const CustomUpdateCancelled();
}

/// Custom fork: one cancellable download with progress and checksum verification.
///
/// A finished file stays in [directory], so installing again after the system
/// dialog was cancelled or never came needs no second download.
class CustomUpdateDownload {
  CustomUpdateDownload({
    required this.url,
    required this.directory,
    required String serverFile,
    required int build,
    this.sha256Hex,
    this.expectedSize,
    this.fastSha256,
  }) : _stem = _stemOf(serverFile),
       fileName = '${_stemOf(serverFile)}-$build${serverFile.substring(_stemOf(serverFile).length)}';

  /// No data for this long counts as a failed download.
  static const _stallTimeout = Duration(seconds: 30);
  static const _progressInterval = Duration(milliseconds: 100);
  static const _writeBufferSize = 1024 * 1024;

  final Uri url;
  final Directory directory;
  final String _stem;

  /// Carries the build number. Android takes an install request for the same
  /// file as last time for the finished one and then shows no dialog at all.
  final String fileName;
  final String? sha256Hex;

  /// Size from version.json, used when the server sends no Content-Length.
  final int? expectedSize;

  /// Checksum of the file at a path, worked out by the system. Dart needs very
  /// long for a whole APK on the stick, and only steps in when this fails.
  final Future<String?> Function(String path)? fastSha256;

  final ValueNotifier<CustomUpdateProgress> progress = ValueNotifier(const CustomUpdateProgress());
  final HttpClient _client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  bool _cancelled = false;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    // Aborts a pending request or a running transfer right away.
    _client.close(force: true);
  }

  void _throwIfCancelled() {
    if (_cancelled) throw const CustomUpdateCancelled();
  }

  static String _stemOf(String file) {
    final dot = file.lastIndexOf('.');
    return dot < 0 ? file : file.substring(0, dot);
  }

  File get _target => File('${directory.path}${Platform.pathSeparator}$fileName');

  /// Holds the checksum [_target] had when it was verified.
  File get _mark => File('${_target.path}.ok');

  /// Whether this build was downloaded and verified before.
  Future<bool> isReady() async {
    final expected = sha256Hex;
    if (expected == null || expected.isEmpty) return false;
    try {
      if (!await _target.exists() || !await _mark.exists()) return false;
      if (expectedSize != null && await _target.length() != expectedSize) return false;
      return (await _mark.readAsString()).toLowerCase() == expected.toLowerCase();
    } on FileSystemException {
      return false;
    }
  }

  /// Removes downloads of other builds, and with [all] this one too.
  Future<void> cleanUp({bool all = false}) async {
    try {
      await for (final entry in directory.list(followLinks: false)) {
        if (entry is! File) continue;
        final name = entry.uri.pathSegments.last;
        if (name != _stem && !name.startsWith('$_stem.') && !name.startsWith('$_stem-')) continue;
        if (!all && (name == fileName || name == '$fileName.ok')) continue;
        await entry.delete();
      }
    } catch (e) {
      appLogger.d('Could not remove old updates: $e');
    }
  }

  Future<File> run() async {
    final target = _target;
    if (await isReady()) return target;
    _throwIfCancelled();
    await cleanUp(all: true);
    final partial = File('${target.path}.part');
    try {
      await _transfer(partial);
      _throwIfCancelled();
      await _verify(partial);
      _throwIfCancelled();
      if (await target.exists()) await target.delete();
      final finished = await partial.rename(target.path);
      if (sha256Hex != null) await _mark.writeAsString(sha256Hex!, flush: true);
      return finished;
    } catch (_) {
      try {
        if (await partial.exists()) await partial.delete();
      } catch (e) {
        appLogger.d('Could not delete partial update: $e');
      }
      // Closing the client surfaces as a network error; report the real cause.
      _throwIfCancelled();
      rethrow;
    } finally {
      _client.close(force: true);
    }
  }

  Future<void> _transfer(File partial) async {
    _throwIfCancelled();
    final request = await _client.getUrl(url).timeout(_stallTimeout);
    final response = await request.close().timeout(_stallTimeout);
    if (response.statusCode != 200) throw HttpException('HTTP ${response.statusCode}', uri: url);

    final total = response.contentLength > 0 ? response.contentLength : expectedSize;
    var received = 0;
    progress.value = CustomUpdateProgress(totalBytes: total);

    final sinceUpdate = Stopwatch()..start();
    final buffer = BytesBuilder(copy: false);
    final output = await partial.open(mode: FileMode.write);
    try {
      await for (final chunk in response.timeout(_stallTimeout)) {
        _throwIfCancelled();
        received += chunk.length;
        buffer.add(chunk);
        if (buffer.length >= _writeBufferSize) await output.writeFrom(buffer.takeBytes());
        if (sinceUpdate.elapsed >= _progressInterval) {
          sinceUpdate.reset();
          progress.value = CustomUpdateProgress(receivedBytes: received, totalBytes: total);
        }
      }
      if (buffer.isNotEmpty) await output.writeFrom(buffer.takeBytes());
    } finally {
      await output.close();
    }
    progress.value = CustomUpdateProgress(receivedBytes: received, totalBytes: total);
  }

  Future<void> _verify(File partial) async {
    final expected = sha256Hex;
    if (expected == null || expected.isEmpty) return;
    progress.value = CustomUpdateProgress(
      receivedBytes: progress.value.receivedBytes,
      totalBytes: progress.value.totalBytes,
      verifying: true,
    );
    final actual = await _fastSha256(partial.path) ?? await _sha256OfFile(partial.path);
    if (actual.toLowerCase() != expected.toLowerCase()) throw Exception('Prüfsumme stimmt nicht');
  }

  Future<String?> _fastSha256(String path) async {
    try {
      return await fastSha256?.call(path);
    } catch (e) {
      appLogger.d('No checksum from the system: $e');
      return null;
    }
  }
}

/// Hashes in a background isolate so the UI stays smooth on slow devices.
/// Top level so the closure captures nothing but the path.
Future<String> _sha256OfFile(String path) =>
    Isolate.run(() async => (await sha256.bind(File(path).openRead()).first).toString());
