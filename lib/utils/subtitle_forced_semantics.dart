import '../media/media_source_info.dart';
import '../mpv/mpv.dart';
import 'language_codes.dart';
import 'track_label_builder.dart';

/// Effective forced-ness, mirroring server behavior (#1716/#1717): a subtitle
/// stream counts as forced when its flag is set OR its title says "forced".
/// Every forced comparison must use these getters on BOTH sides — the raw
/// flags stay untouched so parsing and the file-info UI keep server truth.

extension MediaSubtitleTrackForcedSemantics on MediaSubtitleTrack {
  bool get effectiveForced => forced || titleSaysForced(title) || titleSaysForced(displayTitle);
}

extension SubtitleTrackForcedSemantics on SubtitleTrack {
  bool get effectiveForced => isForced || titleSaysForced(title);
}

/// Custom fork: where among [subtitles] the one is that is for the foreign
/// parts only without saying so, or null. Releases often put such a one first:
/// without a title, on by default, in the language of the default audio, which
/// nobody needs in full. It only counts as one while the video has another in
/// the same language to fall back on.
int? unmarkedForcedIndex<S, A>(
  List<S> subtitles,
  List<A> audio, {
  required bool Function(S track) isDefault,
  required bool Function(S track) isForced,
  required bool Function(S track) isExternal,
  required String? Function(S track) title,
  required String? Function(S track) language,
  required bool Function(A track) isDefaultAudio,
  required String? Function(A track) audioLanguage,
}) {
  final spoken = {
    for (final track in audio)
      if (isDefaultAudio(track)) _twoLetters(audioLanguage(track)),
  };
  final own = [
    for (final (index, track) in subtitles.indexed)
      if (!isExternal(track)) index,
  ];
  final preset = [
    for (final index in own)
      if (isDefault(subtitles[index])) index,
  ];
  if (spoken.length != 1 || preset.length != 1) return null;
  final found = subtitles[preset.single];
  final code = _twoLetters(language(found));
  if (code == null || code != spoken.single || isForced(found) || (title(found)?.trim().isNotEmpty ?? false)) {
    return null;
  }
  final hasFull = own.any((index) {
    final other = subtitles[index];
    return index != preset.single &&
        !isForced(other) &&
        !titleSaysForced(title(other)) &&
        !_commentary.hasMatch(title(other) ?? '') &&
        _twoLetters(language(other)) == code;
  });
  return hasFull ? preset.single : null;
}

final _commentary = RegExp('comment|kommentar', caseSensitive: false);

String? _twoLetters(String? language) => language == null ? null : LanguageCodes.getIso6391Code(language);

/// [tracks] of the player with the unmarked one marked.
List<SubtitleTrack> withForcedMarked(List<SubtitleTrack> tracks, List<AudioTrack> audio) {
  final index = unmarkedForcedIndex(
    tracks,
    audio,
    isDefault: (track) => track.isDefault,
    isForced: (track) => track.effectiveForced,
    isExternal: (track) => track.isExternal,
    title: (track) => track.title,
    language: (track) => track.language,
    isDefaultAudio: (track) => track.isDefault,
    audioLanguage: (track) => track.language,
  );
  if (index == null) return tracks;
  return [...tracks]..[index] = tracks[index].copyWith(isForced: true);
}
