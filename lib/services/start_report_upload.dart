import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../utils/app_logger.dart';
import 'custom_updater.dart' show customBuildNumber, customFlavor;
import 'playback_start_trace.dart';
import 'plex_client.dart';
import 'start_times.dart';

/// Custom fork ("Startzeiten messen" or "Debug" switch): sends the times of every start to the home
/// server, where the container in `custom/server` collects them in one
/// file to share. A TV has no other way to get the text out.
///
/// The text is the one the player copies: no addresses, no tokens, no titles.
/// Away from home it goes through Plex instead, see [viaPlex]. Only when that
/// does not work either, the latest ones wait for the next start.
class StartReportUpload {
  StartReportUpload._();

  /// Next to the container with the builds; its page shows and copies the file.
  static const address = 'http://10.1.1.3:8098';

  static const _maxWaiting = 20;

  /// The last facts arrive about two seconds after the picture.
  static const _settle = Duration(seconds: 4);

  /// Nobody gives up on a start earlier because of it.
  static const _tooLong = Duration(seconds: 5);

  static final List<StartReport> _waiting = [];
  static bool _sending = false;

  /// The server of the latest start, to go through when away from home.
  static PlexClient? _plex;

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
  /// [client] and [itemId] say what was started, for the server tasks.
  static void schedule(
    int run, {
    required String player,
    required bool isTranscoding,
    PlexClient? client,
    String? itemId,
  }) {
    if (!PlaybackStartTrace.wantsPlayerLog || customBuildNumber <= 0) return;
    if (client != null) _plex = client;
    final key = StartTimes.keyFor(client?.config.clientIdentifier, itemId);
    Timer(_settle, () {
      final trace = PlaybackStartTrace.instance;
      // Another start has taken its place, or it was given up. After a while
      // that is a video that would not start, and worth knowing.
      if (trace.run != run || trace.isRunning) return;
      if (trace.abandoned && trace.total < _tooLong) return;
      final shown = !trace.abandoned && !trace.failed;
      if (key != null && shown) StartTimes.note(key, trace.total);
      _enqueue(
        StartReport(
          device: _device,
          text: trace.report(
            heading: heading(player: player, isTranscoding: isTranscoding),
          ),
          key: shown ? key : null,
          total: shown ? trace.total : null,
        ),
      );
    });
  }

  /// Sends something else worth knowing, under the same conditions.
  static void send(String text) {
    if (!PlaybackStartTrace.wantsPlayerLog || customBuildNumber <= 0) return;
    _enqueue(StartReport(device: _device, text: 'Plezy Build $customBuildNumber ($_device)\n$text'));
  }

  static void _enqueue(StartReport report) {
    _waiting.add(report);
    if (_waiting.length > _maxWaiting) _waiting.removeAt(0);
    unawaited(_send());
  }

  static Future<void> _send() async {
    if (_sending) return;
    _sending = true;
    try {
      while (_waiting.isNotEmpty) {
        final report = _waiting.first;
        if (!await toHome(report) && !await viaPlex(report, _plex)) return;
        _waiting.remove(report);
      }
    } finally {
      _sending = false;
    }
  }

  @visibleForTesting
  static Future<bool> toHome(StartReport report) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    try {
      final body = utf8.encode(report.text);
      final request = await client.postUrl(Uri.parse('$address/start'));
      request.headers
        ..contentType = ContentType('text', 'plain', charset: 'utf-8')
        ..set('X-Plezy-Device', report.device)
        ..set('X-Plezy-Id', report.id);
      if (report.key case final key?) request.headers.set('X-Plezy-Key', key);
      if (report.total case final total?) request.headers.set('X-Plezy-Ms', total.inMilliseconds);
      request.contentLength = body.length;
      request.add(body);
      final response = await request.close().timeout(const Duration(seconds: 5));
      await response.drain<void>();
      return response.statusCode < 300;
    } catch (e) {
      appLogger.d('Start times not sent to the home server', error: e);
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// Plex is reachable from everywhere and has an official way to write into
  /// its log, where the container reads the report. It is open to the owner of
  /// the server only, see [PlexClient.writeToServerLog].
  @visibleForTesting
  static Future<bool> viaPlex(StartReport report, PlexClient? client) async {
    if (client == null) return false;
    try {
      return await client.writeToServerLog(report.toLogLines());
    } catch (e) {
      appLogger.d('Start times not sent through Plex', error: e);
      return false;
    }
  }
}

class StartReport {
  StartReport({required this.device, required this.text, this.key, this.total, String? id}) : id = id ?? _newId();

  final String device;
  final String text;

  /// See [StartTimes.keyFor].
  final String? key;
  final Duration? total;

  /// Tells the server that it has this one already, should it come twice.
  final String id;

  /// Nobody documents how long a line of the log may be.
  static const _perLine = 800;

  static String _newId() => Random().nextInt(1 << 32).toRadixString(16).padLeft(8, '0');

  /// "PLEZY1-id-number-count-data." for each line, packed and in letters that
  /// survive whatever the log does to a text. `custom/server/plexprotokoll.py`
  /// puts them together again.
  List<String> toLogLines() {
    final content = {'d': device, 't': text, 'k': ?key, 'ms': ?total?.inMilliseconds};
    final data = base64Url.encode(gzip.encode(utf8.encode(jsonEncode(content)))).replaceAll('=', '');
    final count = (data.length / _perLine).ceil();
    return [
      for (var i = 0; i < count; i++)
        'PLEZY1-$id-${i + 1}-$count-${data.substring(i * _perLine, min(data.length, (i + 1) * _perLine))}.',
    ];
  }
}
