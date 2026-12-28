import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../utils/app_logger.dart';
import '../utils/codec_utils.dart';

/// Custom fork: where the file of a subtitle lies that joins a running video.
///
/// The app fetches it instead of leaving its address to the player: the app's
/// connection to the server is open already, and the player never waits for the
/// network while the video is on.
class AddedSubtitleFile {
  const AddedSubtitleFile._();

  static const _folder = 'added_subtitles';

  /// Fetches the file of the source row [streamId] with [download], which is
  /// handed the path to write to, and returns that path.
  ///
  /// The files of earlier additions go at the same time. A player reads such a
  /// file when it takes it in, so none of them is needed any more.
  static Future<String> fetch({
    required int streamId,
    required String? codec,
    required Future<void> Function(String path) download,
  }) async {
    final folder = Directory(path.join((await getTemporaryDirectory()).path, _folder));
    await _empty(folder);
    await folder.create(recursive: true);
    final file = path.join(folder.path, '$streamId.${CodecUtils.getSubtitleExtension(codec)}');
    await download(file);
    return file;
  }

  static Future<void> _empty(Directory folder) async {
    try {
      if (await folder.exists()) await folder.delete(recursive: true);
    } catch (e) {
      // Windows keeps a file that is still open. It goes the next time.
      appLogger.d('Added subtitles: earlier files stay', error: e);
    }
  }
}
