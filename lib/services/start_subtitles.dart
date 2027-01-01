import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../utils/app_logger.dart';
import '../utils/codec_utils.dart';

/// Custom fork: the subtitle files next to a video, fetched before play is
/// pressed.
///
/// mpv opens such files one after the other before it starts, and the server
/// takes 50 ms for each, half a second for one it has to fit to the voices
/// first. The player gets the path to the copy instead; see
/// `PlayerNative.open`.
class StartSubtitles {
  StartSubtitles();

  static const _folder = 'start_subtitles';

  /// A file on the server may be replaced under the same address.
  static const lifetime = Duration(minutes: 30);

  /// More than this many files belong to a video nobody watches this way.
  static const maxPerVideo = 6;
  static const _maxFiles = 60;

  /// Text only: mpv finds the second file of a pair by its address.
  static const _codecs = {'srt', 'subrip', 'ass', 'ssa', 'vtt', 'webvtt'};

  /// Whether [fetch] would fetch a file of this kind.
  static bool takes(String? codec) => _codecs.contains(codec?.toLowerCase());

  /// Address → copy. Oldest first.
  final Map<String, ({String path, DateTime at})> _files = {};
  final Set<String> _running = {};
  Future<Directory>? _ready;
  int _next = 0;

  /// Fetches what is missing of [subtitles] with [download], which is handed
  /// address and path. Never throws; what fails the player fetches itself.
  Future<void> fetch(
    Iterable<({String url, String? codec})> subtitles, {
    required Future<void> Function(String url, String path) download,
  }) => Future.wait([
    for (final (:url, :codec) in subtitles.take(maxPerVideo))
      if (takes(codec) && pathOf(url) == null && _running.add(url))
        _fetch(url, codec, download).whenComplete(() => _running.remove(url)),
  ]);

  Future<void> _fetch(String url, String? codec, Future<void> Function(String url, String path) download) async {
    try {
      final folder = await (_ready ??= _emptyFolder().onError<Object>((e, stack) {
        _ready = null;
        Error.throwWithStackTrace(e, stack);
      }));
      final file = path.join(folder.path, '${_next++}.${CodecUtils.getSubtitleExtension(codec)}');
      await download(url, file);
      if (await File(file).length() == 0) return;
      final old = _files.remove(url);
      _files[url] = (path: file, at: DateTime.now());
      if (old != null) await _delete(old.path);
      while (_files.length > _maxFiles) {
        final oldest = _files.keys.first;
        await _delete(_files.remove(oldest)!.path);
      }
    } catch (e) {
      appLogger.d('Subtitle not fetched ahead', error: e);
    }
  }

  /// The copy of the file at [url], if there is a recent one.
  String? pathOf(String url) {
    final file = _files[url];
    return file == null || DateTime.now().difference(file.at) >= lifetime ? null : file.path;
  }

  /// The copies there are of [urls].
  Map<String, String> pathsOf(Iterable<String> urls) => {for (final url in urls) url: ?pathOf(url)};

  /// The player could not start with them.
  void forget(Iterable<String> urls) => urls.forEach(_files.remove);

  /// Forgets everything, as a fresh app would.
  @visibleForTesting
  void resetForTesting() {
    _files.clear();
    _running.clear();
    _ready = null;
  }

  static Future<Directory> _emptyFolder() async {
    final folder = Directory(path.join((await getTemporaryDirectory()).path, _folder));
    try {
      if (await folder.exists()) await folder.delete(recursive: true);
    } catch (e) {
      appLogger.d('Earlier subtitles stay', error: e);
    }
    return folder.create(recursive: true);
  }

  static Future<void> _delete(String file) async {
    try {
      await File(file).delete();
    } catch (_) {
      // Windows keeps a file that is still open. It goes with the next start.
    }
  }
}
