import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../utils/app_logger.dart';
import '../utils/platform_detector.dart';
import '../utils/platform_http_client_stub.dart' if (dart.library.io) '../utils/platform_http_client_io.dart';
import 'media_file_warmer.dart' show isHomeNetworkHost;
import 'start_report_upload.dart';

/// Custom fork: trailers on a TV that is kept off the internet.
///
/// Plex does not have the trailers itself. It sends the player on to their
/// provider, where such a TV never gets an answer. So the app asks Plex where
/// the trailer lies and plays it through the home server instead
/// (`custom/server/trailer.py`), which fetches it. Only the provider's address
/// goes there, nothing of Plex.
class HomeTrailer {
  HomeTrailer._();

  static const _provider = 'internetvideoarchive.net';
  static const _timeout = Duration(seconds: 5);

  /// As long as what was read ahead of it counts.
  static const _lasts = Duration(minutes: 30);

  /// Path at Plex → address at the home server.
  static final Map<String, ({Uri address, DateTime at})> _known = {};

  /// Whether [source], a file at Plex, lies at the provider.
  static bool isTrailer(Uri source) => source.path.contains('/services/iva/');

  /// Whether this device plays [source] through the home server.
  static bool isNeededFor(Uri source) => PlatformDetector.isTV() && isTrailer(source) && isHomeNetworkHost(source.host);

  /// The address at the home server that plays [source], null when Plex does not
  /// say where the trailer lies. Takes no headers.
  static Future<Uri?> addressFor(Uri source, {Map<String, String>? headers, http.Client? client}) async {
    final known = _known[source.path];
    if (known != null && DateTime.now().difference(known.at) < _lasts) return known.address;
    final asking = client ?? createPlatformClient();
    try {
      final request = http.Request('GET', source)
        ..followRedirects = false
        ..headers.addAll(headers ?? const {});
      final response = await asking.send(request).timeout(_timeout);
      unawaited(response.stream.listen(null, onError: (Object _) {}).cancel());
      final location = response.isRedirect || (response.statusCode >= 300 && response.statusCode < 400)
          ? response.headers['location']
          : null;
      final address = location == null ? null : throughHome(source.resolve(location));
      if (address != null) _known[source.path] = (address: address, at: DateTime.now());
      return address;
    } catch (e) {
      appLogger.d('Trailer not found through the home server', error: e);
      return null;
    } finally {
      if (client == null) asking.close();
    }
  }

  /// [location] in the path, since files are told apart by it.
  static Uri? throughHome(Uri location) {
    final host = location.host.toLowerCase();
    if (location.scheme != 'https' || (host != _provider && !host.endsWith('.$_provider'))) return null;
    final name = base64Url.encode(utf8.encode(location.toString())).replaceAll('=', '');
    return Uri.parse('${StartReportUpload.address}/trailer/iva/$name');
  }

  static void resetForTesting() => _known.clear();
}
