import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../utils/app_logger.dart';
import 'custom_updater.dart' show customBuildNumber, customFlavor;
import 'playback_start_trace.dart';

/// Custom fork ("Startzeiten messen" or "Debug" switch): sends the times of every start to the home
/// server, where the container in `custom/server` collects them in one
/// file to share. A TV has no other way to get the text out.
///
/// The text is the one the player copies: no addresses, no tokens, no titles.
/// Out of reach of the server, the latest ones wait for the next start.
class StartReportUpload {
  StartReportUpload._();

  /// Next to the container with the builds; its page shows and copies the file.
  static const address = 'http://10.1.1.3:8098';

  static const _maxWaiting = 20;

  /// The last facts arrive about two seconds after the picture.
  static const _settle = Duration(seconds: 4);

  /// Nobody gives up on a start earlier because of it.
  static const _tooLong = Duration(seconds: 5);

  static final List<String> _waiting = [];
  static bool _sending = false;

  static String get _device => customFlavor.isEmpty ? defaultTargetPlatform.name : customFlavor;

  /// The first line of the text, for a start with [player] ("MPV").
  static String heading({required String player, required bool? isTranscoding}) {
    final method = switch (isTranscoding) {
      true => ', Transcoding',
      false => ', Direct Play',
      null => '',
    };
    return 'Plezy Build $customBuildNumber ($_device, $player$method)';
  }

  /// Sends the start with number [run] once everything about it is known.
  static void schedule(int run, {required String player, required bool isTranscoding}) {
    if (!PlaybackStartTrace.wantsPlayerLog || customBuildNumber <= 0) return;
    Timer(_settle, () {
      final trace = PlaybackStartTrace.instance;
      // Another start has taken its place, or it was given up. After a while
      // that is a video that would not start, and worth knowing.
      if (trace.run != run || trace.isRunning) return;
      if (trace.abandoned && trace.total < _tooLong) return;
      _enqueue(
        trace.report(
          heading: heading(player: player, isTranscoding: isTranscoding),
        ),
      );
    });
  }

  /// Sends something else worth knowing, under the same conditions.
  static void send(String text) {
    if (!PlaybackStartTrace.wantsPlayerLog || customBuildNumber <= 0) return;
    _enqueue('Plezy Build $customBuildNumber ($_device)\n$text');
  }

  static void _enqueue(String text) {
    _waiting.add(text);
    if (_waiting.length > _maxWaiting) _waiting.removeAt(0);
    unawaited(_send());
  }

  static Future<void> _send() async {
    if (_sending) return;
    _sending = true;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    try {
      while (_waiting.isNotEmpty) {
        final text = _waiting.first;
        final body = utf8.encode(text);
        final request = await client.postUrl(Uri.parse('$address/start'));
        request.headers
          ..contentType = ContentType('text', 'plain', charset: 'utf-8')
          ..set('X-Plezy-Device', _device);
        request.contentLength = body.length;
        request.add(body);
        final response = await request.close().timeout(const Duration(seconds: 5));
        await response.drain<void>();
        if (response.statusCode >= 300) return;
        _waiting.remove(text);
      }
    } catch (e) {
      appLogger.d('Start times not sent', error: e);
    } finally {
      client.close(force: true);
      _sending = false;
    }
  }
}
