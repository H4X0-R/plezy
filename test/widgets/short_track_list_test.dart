import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/models/plex/plex_subtitle_search_result.dart';
import 'package:plezy/services/online_subtitles.dart';
import 'package:plezy/widgets/video_controls/helpers/short_track_list.dart';

void main() {
  ShortTrack track(String? code, String label, {bool special = false, bool external = false, bool selected = false}) {
    return ShortTrack(
      id: label,
      languageCode: code,
      label: label,
      special: special,
      external: external,
      selected: selected,
      select: () {},
    );
  }

  List<String> labels(List<ShortTrack> tracks, {List<String> first = const ['de', 'en'], int? limit = 4}) => [
    for (final row in shortTrackList(tracks, first: first, limit: limit)) row.label,
  ];

  group('shortTrackList', () {
    test('one for each language, the wanted languages first', () {
      expect(
        labels([
          track('fr', 'fr AC3'),
          track('en', 'en TrueHD'),
          track('en', 'en AC3'),
          track('de', 'de AC3'),
          track('de', 'de Stereo'),
        ]),
        ['de AC3', 'en TrueHD', 'fr AC3'],
      );
    });

    test('the one that plays stands for its language', () {
      expect(labels([track('de', 'one'), track('de', 'two', selected: true)]), ['two']);
    });

    test('else the first that came with the video, then the file added last', () {
      final files = [track('de', 'older', external: true), track('de', 'newer', external: true)];
      expect(labels([...files, track('de', 'inside'), track('de', 'second')]), ['inside']);
      expect(labels([...files, track('de', 'forced', special: true)]), ['newer']);
    });

    test('commentaries never stand for a language, even while they play', () {
      expect(labels([track('de', 'comment', special: true, selected: true), track('de', 'film')]), ['film']);
      expect(labels([track('fr', 'comment', special: true)]), isEmpty);
    });

    test('stops at the limit without losing the one that plays', () {
      final tracks = [
        for (final code in ['fr', 'it', 'es', 'pl', 'de']) track(code, code, selected: code == 'pl'),
      ];
      expect(labels(tracks), ['de', 'fr', 'it', 'pl']);
      expect(labels(tracks.sublist(0, 4)), ['fr', 'it', 'es', 'pl']);
      expect(labels(tracks, limit: null), ['de', 'fr', 'it', 'es', 'pl']);
    });

    test('tracks without a language are told apart by their label', () {
      expect(labels([track(null, 'Track 1'), track(null, 'Track 2')]), ['Track 1', 'Track 2']);
    });
  });

  test('knows a commentary or a track for the blind by its title', () {
    for (final title in ['Director’s Commentary', 'Kommentar', 'Audiodeskription', 'Hörfilm', 'English AD']) {
      expect(isSpecialAudio(title), isTrue, reason: title);
    }
    for (final title in [null, 'Deutsch AC3 5.1', 'Adaptation', 'Surround']) {
      expect(isSpecialAudio(title), isFalse, reason: title);
    }
  });

  test('knows a subtitle for the foreign parts only by its title', () {
    for (final title in ['forced', 'Deutsch (forced)', 'GER FORCED SRT', 'Deutsch (Erzwungen)']) {
      expect(isForcedSubtitle([null, title]), isTrue, reason: title);
    }
    expect(isForcedSubtitle([null, 'FULL', 'SDH (PGS)', 'unforced']), isFalse);
  });

  group('OnlineSubtitles', () {
    PlexSubtitleSearchResult result(
      String key, {
      double? score,
      bool perfect = false,
      bool forced = false,
      bool impaired = false,
    }) => PlexSubtitleSearchResult(
      id: 1,
      key: key,
      score: score,
      perfectMatch: perfect,
      forced: forced,
      hearingImpaired: impaired,
    );
    List<String> keys(List<PlexSubtitleSearchResult> results) => [for (final result in results) result.key];
    List<String> ranked(List<PlexSubtitleSearchResult> results) => keys(OnlineSubtitles.rank(results));

    test('one made for this file comes first, then the better score', () {
      expect(ranked([result('a', score: 9), result('b', score: 2, perfect: true)]), ['b', 'a']);
      expect(ranked([result('a', score: 2), result('b', score: 9)]), ['b', 'a']);
      expect(ranked([result('a', impaired: true), result('b')]), ['b', 'a']);
      expect(ranked([result('a'), result('b'), result('c')]), ['a', 'b', 'c']);
    });

    test('never one for the foreign parts only', () {
      expect(ranked([result('a', score: 9, forced: true), result('b')]), ['b']);
      expect(ranked([result('a', forced: true), result('')]), isEmpty);
    });

    test('three are worth a try, those that never came last', () {
      final results = [
        for (final key in ['w', 'x', 'y', 'z']) result(key),
      ];
      expect(keys(OnlineSubtitles.instance.worthTrying(results)), ['w', 'x', 'y']);
      OnlineSubtitles.instance.neverCame(results.first);
      expect(keys(OnlineSubtitles.instance.worthTrying(results)), ['x', 'y', 'z']);
      expect(keys(OnlineSubtitles.instance.worthTrying(results.take(2).toList())), ['x', 'w']);
    });
  });
}
