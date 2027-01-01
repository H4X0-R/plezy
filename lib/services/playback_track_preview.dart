import '../media/media_item.dart';
import '../media/media_server_user_profile.dart';
import '../media/media_source_info.dart';
import '../mpv/mpv.dart';
import 'playback_subtitle_resolver.dart';
import 'track_selection_service.dart';

/// What the player will do with an item's tracks, decided before playback by
/// the same selection ladder the player runs ([TrackSelectionService]) over
/// the same [MediaSourceInfo] playback consumes. Two ladder inputs are
/// genuinely unknowable here — a manual choice carried from a previous
/// episode, and a Plex transcode decision — everything else is the real thing.
class PlaybackTrackPreview {
  /// The source's audio and subtitle rows, as the player will see them.
  final MediaSourceInfo source;

  /// The audio row the ladder picks; null when the file carries no audio rows.
  final MediaAudioTrack? audio;

  /// The subtitle row the ladder picks; null means subtitles start off.
  final MediaSubtitleTrack? subtitle;

  const PlaybackTrackPreview({required this.source, required this.audio, required this.subtitle});
}

/// Whether [source] carries any audio or subtitle row. A cached source can
/// come back empty for a file the server has not probed; a preview built on
/// it would announce "Off" for tracks the file may well have.
bool mediaSourceHasTrackRows(MediaSourceInfo source) =>
    source.audioTracks.isNotEmpty || source.subtitleTracks.isNotEmpty;

/// Run the player's selection ladder for [item] over [source] ahead of
/// playback — the [MediaSourceInfo] the backend mapped for the version Play
/// will start, so the preview and the player read one set of rows and one
/// set of server defaults.
///
/// The ladder ranks the same source-derived descriptors
/// ([PlaybackSubtitleResolver.audioTracksForSource] and
/// [PlaybackSubtitleResolver.subtitleTrackForSource]) the playback resolver
/// ranks before the native player has produced its tracks.
///
/// Returns null when [source] has no track rows (see
/// [mediaSourceHasTrackRows]) — the caller shows nothing rather than a guess.
PlaybackTrackPreview? previewPlaybackTracks(MediaItem item, MediaSourceInfo source, {MediaServerUserProfile? profile}) {
  if (!mediaSourceHasTrackRows(source)) return null;
  final service = TrackSelectionService(profileSettings: profile, metadata: item, plexMediaInfo: source);

  final audioResult = service.selectAudioTrack(PlaybackSubtitleResolver.audioTracksForSource(source), null);
  final audio = audioResult == null ? null : _sourceAudioRow(source, audioResult.track);
  final subtitleResult = service.selectSubtitleTrack(
    [for (final row in source.subtitleTracks) PlaybackSubtitleResolver.subtitleTrackForSource(row)],
    null,
    audioResult?.track,
    waitForPendingSource: false,
  );
  final subtitle = subtitleResult == null ? null : _sourceSubtitleRow(source, subtitleResult.track);

  return PlaybackTrackPreview(source: source, audio: audio, subtitle: subtitle);
}

/// Custom fork: the number the player will give the audio track that the
/// selection ladder is going to pick, so it can open the file with that track
/// at once. Otherwise it starts with the container's default and changes over,
/// which opens the audio output twice.
///
/// Players count the audio tracks of a file from 1, in container order. Null
/// when the source does not say enough to be sure; the ladder then decides
/// alone, as it does in any case once the tracks are known.
int? expectedAudioTrackNumber(
  MediaItem item,
  MediaSourceInfo? source, {
  AudioTrack? preferred,
  MediaServerUserProfile? profile,
}) {
  if (source == null) return null;
  final embedded = [
    for (final row in source.audioTracks)
      if (!row.external) row,
  ];
  if (embedded.isEmpty || embedded.any((row) => row.index == null)) return null;
  final service = TrackSelectionService(profileSettings: profile, metadata: item, plexMediaInfo: source);
  final result = service.selectAudioTrack(PlaybackSubtitleResolver.audioTracksForSource(source), preferred);
  if (result == null ||
      (result.priority != TrackSelectionPriority.navigation &&
          result.priority != TrackSelectionPriority.serverSelected)) {
    return null;
  }
  final chosen = _sourceAudioRow(source, result.track);
  if (chosen == null || chosen.external) return null;
  return 1 + embedded.where((row) => row.index! < chosen.index!).length;
}

/// Custom fork: the number the player will give the subtitle [sourceStreamId] of
/// [source], so it can open the file with it at once. Null for one in a file of
/// its own, and when the source does not say enough to be sure.
int? expectedSubtitleTrackNumber(MediaSourceInfo? source, int? sourceStreamId) {
  if (source == null || sourceStreamId == null) return null;
  final embedded = [
    for (final row in source.subtitleTracks)
      if (!row.isExternal) row,
  ];
  if (embedded.any((row) => row.index == null)) return null;
  for (final chosen in embedded) {
    if (chosen.id == sourceStreamId) return 1 + embedded.where((row) => row.index! < chosen.index!).length;
  }
  return null;
}

int? _sourceIdOf(String trackId) {
  const prefix = 'source:';
  return trackId.startsWith(prefix) ? int.tryParse(trackId.substring(prefix.length)) : null;
}

MediaAudioTrack? _sourceAudioRow(MediaSourceInfo source, AudioTrack track) {
  final id = _sourceIdOf(track.id);
  if (id == null) return null;
  for (final row in source.audioTracks) {
    if (row.id == id) return row;
  }
  return null;
}

MediaSubtitleTrack? _sourceSubtitleRow(MediaSourceInfo source, SubtitleTrack track) {
  final id = _sourceIdOf(track.id);
  if (id == null) return null;
  for (final row in source.subtitleTracks) {
    if (row.id == id) return row;
  }
  return null;
}
