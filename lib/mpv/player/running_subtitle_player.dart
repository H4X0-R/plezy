import '../models.dart';

/// Custom fork: a player that takes in another subtitle file while its video
/// goes on playing. Players without it have to open the video again.
abstract interface class RunningSubtitlePlayer {
  /// Adds [subtitle], read from [path] on this device, to the video that is
  /// playing, without selecting it. From then on it is listed under its own
  /// [SubtitleTrack.uri], just as if the video had been opened with it.
  ///
  /// False when it did not appear among the tracks.
  Future<bool> addSubtitleToRunningVideo(SubtitleTrack subtitle, {required String path});
}
