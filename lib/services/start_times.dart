import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../utils/app_logger.dart';
import 'custom_updater.dart' show customBuildNumber;
import 'start_report_upload.dart';

/// Custom fork: how long the videos being played took to start, for the server
/// tasks. This device knows its own; those of the others come from the home
/// server, which has them from the start reports.
class StartTimes {
  StartTimes._();

  /// The panel does not wait for it longer. What comes later is there at its
  /// next refresh.
  static const _patience = Duration(milliseconds: 150);

  /// Away from home nobody answers, so it is not asked every time.
  static const _pauseAfterFailure = Duration(minutes: 1);

  static const _keep = 50;

  static final Map<String, Duration> _own = {};
  static Map<String, Duration> _fromServer = const {};
  static Future<void>? _asking;
  static DateTime? _failedAt;

  /// Names a video on a device without telling which, or null if either is
  /// unknown.
  static String? keyFor(String? clientIdentifier, String? itemId) {
    if (clientIdentifier == null || clientIdentifier.isEmpty || itemId == null || itemId.isEmpty) return null;
    return sha256.convert(utf8.encode('$clientIdentifier/$itemId')).toString().substring(0, 16);
  }

  /// A start on this device.
  static void note(String key, Duration total) {
    _own.remove(key);
    _own[key] = total;
    if (_own.length > _keep) _own.remove(_own.keys.first);
  }

  static Duration? of(String? key) => key == null ? null : _own[key] ?? _fromServer[key];

  static Future<void> refresh() async {
    if (customBuildNumber <= 0) return;
    final failedAt = _failedAt;
    if (failedAt != null && DateTime.now().difference(failedAt) < _pauseAfterFailure) return;
    await (_asking ??= _ask().whenComplete(() => _asking = null)).timeout(_patience, onTimeout: () {});
  }

  static Future<void> _ask() async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      _fromServer = await read(client).timeout(const Duration(seconds: 3));
      _failedAt = null;
    } catch (e) {
      _failedAt = DateTime.now();
      appLogger.d('Start times not read', error: e);
    } finally {
      client.close(force: true);
    }
  }

  @visibleForTesting
  static Future<Map<String, Duration>> read(HttpClient client) async {
    final request = await client.getUrl(Uri.parse('${StartReportUpload.address}/dauer'));
    final response = await request.close();
    final body = await utf8.decodeStream(response);
    if (response.statusCode != 200) throw HttpException('HTTP ${response.statusCode}');
    return {
      for (final MapEntry(:key, :value) in (jsonDecode(body) as Map<String, dynamic>).entries)
        if (value is int) key: Duration(milliseconds: value),
    };
  }

  @visibleForTesting
  static void reset() {
    _own.clear();
    _fromServer = const {};
    _failedAt = null;
  }
}
