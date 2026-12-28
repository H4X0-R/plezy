import '../../../utils/language_codes.dart';
import '../../../utils/track_label_builder.dart';

/// Custom fork: a track as the short menu sees it.
class ShortTrack {
  const ShortTrack({
    required this.id,
    required this.languageCode,
    required this.label,
    required this.selected,
    required this.select,
    this.detail,
    this.special = false,
    this.external = false,
  });

  /// Tells it from the others of the same video.
  final String id;

  /// ISO 639-1, null where the track does not say.
  final String? languageCode;

  /// For a track without a language.
  final String label;

  /// The format and the like, for where there is room.
  final String? detail;
  final bool selected;
  final void Function() select;

  /// A commentary, or a subtitle for the foreign parts only: never what its
  /// language alone stands for.
  final bool special;

  /// A file of its own beside the video, such as one from the internet.
  final bool external;

  /// "Deutsch", and nothing more.
  String get name {
    final code = languageCode;
    return (code == null ? null : LanguageCodes.getLanguageName(code)) ?? label;
  }

  String get _group => languageCode ?? label.toLowerCase();
}

/// Whether [title] tells of a commentary or a track for the blind.
bool isSpecialAudio(String? title) => title != null && _specialAudio.hasMatch(title);

final _specialAudio = RegExp(
  r'comment|kommentar|descri(ption|bed|ptive)|audiodes[ck]|hörfilm|isolated|\bAD\b',
  caseSensitive: false,
);

/// Whether one of [titles] tells of a subtitle for the foreign parts only.
bool isForcedSubtitle(Iterable<String?> titles) =>
    titles.any((title) => titleSaysForced(title) || (title ?? '').toLowerCase().contains('erzwungen'));

/// One track for each language, at most [limit] unless null: the languages in
/// [first] at the top, the others as in the file. The track that plays is
/// always among them, unless it is a special one.
List<ShortTrack> shortTrackList(List<ShortTrack> tracks, {List<String> first = const [], int? limit = 4}) {
  final groups = <String, List<ShortTrack>>{};
  for (final track in tracks) {
    if (!track.special) groups.putIfAbsent(track._group, () => []).add(track);
  }
  final keys = [
    for (final code in first)
      if (groups.containsKey(code)) code,
    for (final key in groups.keys)
      if (!first.contains(key)) key,
  ];
  final rows = [for (final key in keys) _forLanguage(groups[key]!)];
  if (limit == null || rows.length <= limit) return rows;
  final playing = rows.indexWhere((track) => track.selected);
  return [...rows.take(playing < limit ? limit : limit - 1), if (playing >= limit) rows[playing]];
}

/// The one that plays; else the first that came with the video; else the file
/// added last, which is the viewer's latest choice.
ShortTrack _forLanguage(List<ShortTrack> tracks) {
  for (final track in tracks) {
    if (track.selected) return track;
  }
  return tracks.firstWhere((track) => !track.external, orElse: () => tracks.last);
}
