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

  List<String> labels(List<ShortTrack> tracks, {List<String> first = const ['de', 'en'], int limit = 4}) => [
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

    test('else the file added last', () {
      expect(
        labels([track('de', 'inside'), track('de', 'older', external: true), track('de', 'newer', external: true)]),
        ['newer'],
      );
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

  group('OnlineSubtitles.pick', () {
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

    test('one made for this file, then the better score', () {
      expect(OnlineSubtitles.pick([result('a', score: 9), result('b', score: 2, perfect: true)])?.key, 'b');
      expect(OnlineSubtitles.pick([result('a', score: 2), result('b', score: 9)])?.key, 'b');
      expect(OnlineSubtitles.pick([result('a', impaired: true), result('b')])?.key, 'b');
      expect(OnlineSubtitles.pick([result('a'), result('b')])?.key, 'a');
    });

    test('never one for the foreign parts only', () {
      expect(OnlineSubtitles.pick([result('a', score: 9, forced: true), result('b')])?.key, 'b');
      expect(OnlineSubtitles.pick([result('a', forced: true), result('')]), isNull);
    });
  });
}
