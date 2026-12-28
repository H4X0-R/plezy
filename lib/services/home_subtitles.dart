import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../media/media_source_info.dart';
import '../media/media_version.dart';
import '../utils/app_logger.dart';
import 'media_file_warmer.dart' show isHomeNetworkHost;
import 'plex_client.dart';

/// Custom fork: subtitles from the container in `custom/untertitel`, which has
/// Bazarr fetch them and put them next to the video. Quicker than the search of
/// Plex, and there when that one is down.
class HomeSubtitles {
  const HomeSubtitles._();

  /// Next to the container for the start times.
  static const _address = 'http://10.1.1.3:8097';

  @visibleForTesting
  static String? debugAddress;

  /// A search with several providers takes its time.
  static const _patience = Duration(seconds: 60);

  /// Only a video that is played at home is looked for there.
  static bool isNear(PlexClient client) => debugAddress != null || isNearAddress(client.config.baseUrl);

  @visibleForTesting
  static bool isNearAddress(String url) {
    final host = Uri.tryParse(url)?.host;
    return host != null && isHomeNetworkHost(host);
  }

  /// Has the subtitle fetched, unless it lies there already. [version] is the
  /// one playing. Without a file name there is nothing to find it by.
  static Future<HomeSubtitleAnswer> fetch({
    required MediaVersion? version,
    required bool isMovie,
    required int? season,
    required int? episode,
    required String languageCode,
  }) async {
    final file = version?.parts.firstOrNull?.file;
    if (file == null || file.isEmpty) return const HomeSubtitleAnswer.without('ohne Dateinamen');
    final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 1500);
    try {
      final request = await client.postUrl(Uri.parse('${debugAddress ?? _address}/laden'));
      final body = utf8.encode(
        jsonEncode({
          'datei': file,
          'art': isMovie ? 'movie' : 'episode',
          'staffel': season,
          'folge': episode,
          'sprache': languageCode,
        }),
      );
      request.headers.contentType = ContentType.json;
      request.contentLength = body.length;
      request.add(body);
      final response = await request.close().timeout(_patience);
      final text = await response.transform(utf8.decoder).join().timeout(const Duration(seconds: 10));
      return response.statusCode == 200 && text.trim().isNotEmpty
          ? HomeSubtitleAnswer.found(text)
          // Its answers are single words of its own.
          : HomeSubtitleAnswer.without(
              RegExp(r'^[a-z-]{1,20}$').firstMatch(text)?.group(0) ?? 'Antwort ${response.statusCode}',
            );
    } catch (e) {
      appLogger.d('No subtitle from the home server', error: e);
      return const HomeSubtitleAnswer.without('nicht erreicht');
    } finally {
      client.close(force: true);
    }
  }
}

/// The file as [text], or a word on [why] there is none.
class HomeSubtitleAnswer {
  const HomeSubtitleAnswer.found(String this.text) : why = 'gefunden';

  const HomeSubtitleAnswer.without(this.why) : text = null;

  final String? text;
  final String why;
}

/// Custom fork: a subtitle that is on the screen before the server of the video
/// knows its file. Its number is one no server gives.
class HomeSubtitleTrack extends MediaSubtitleTrack {
  HomeSubtitleTrack._(int number, {required this.text, required String super.languageCode, required super.displayTitle})
    : super(id: -number, codec: 'srt', selected: false, forced: false, key: '/plezy-untertitel/$number-$languageCode');

  factory HomeSubtitleTrack(String text, {required String languageCode, required String? name}) =>
      HomeSubtitleTrack._(++_count, text: text, languageCode: languageCode, displayTitle: name);

  static int _count = 0;

  final String text;

  static bool isId(int? sourceStreamId) => sourceStreamId != null && sourceStreamId < 0;
}
