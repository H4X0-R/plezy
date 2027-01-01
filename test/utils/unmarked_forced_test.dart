import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/mpv/mpv.dart';
import 'package:plezy/services/file_info_parser.dart';
import 'package:plezy/utils/subtitle_forced_semantics.dart';

/// Custom fork: a subtitle for the foreign parts only that does not say so.
void main() {
  const german = AudioTrack(id: '1', language: 'ger', isDefault: true);
  const english = AudioTrack(id: '2', language: 'eng');
  const preset = SubtitleTrack(id: '1', language: 'ger', codec: 'subrip', isDefault: true);
  const full = SubtitleTrack(id: '2', language: 'ger', codec: 'hdmv_pgs_subtitle');
  const other = SubtitleTrack(id: '3', language: 'eng', codec: 'hdmv_pgs_subtitle');

  List<String> forced(List<SubtitleTrack> tracks, [List<AudioTrack> audio = const [german, english]]) => [
    for (final track in withForcedMarked(tracks, audio))
      if (track.isForced) track.id,
  ];

  test('the preset one without a title beside another in the language of the audio', () {
    expect(forced([preset, full, other]), ['1']);
  });

  test('stays what it is while it may be a full one', () {
    expect(forced([preset, other]), isEmpty, reason: 'the only one in its language');
    expect(forced([preset.copyWith(title: 'Full'), full, other]), isEmpty, reason: 'it has a title');
    expect(forced([preset.copyWith(isDefault: false), full, other]), isEmpty, reason: 'it is not preset');
    expect(forced([preset, full.copyWith(isDefault: true), other]), isEmpty, reason: 'both are preset');
    expect(forced([preset, full, other], const [english]), isEmpty, reason: 'no audio is preset');
    expect(
      forced([preset, full, other], [german.copyWith(isDefault: false), english.copyWith(isDefault: true)]),
      isEmpty,
      reason: 'the audio is in another language',
    );
  });

  test('needs a full one in the file to fall back on', () {
    expect(forced([preset, full.copyWith(isForced: true), other]), ['2']);
    expect(forced([preset, full.copyWith(title: 'Kommentar'), other]), isEmpty);
    expect(forced([preset, full.copyWith(isExternal: true), other]), isEmpty);
  });

  test('the rows of Plex agree with the player', () {
    final streams = walkStreams([
      {'streamType': 2, 'id': 1, 'languageCode': 'deu', 'default': true},
      {'streamType': 2, 'id': 2, 'languageCode': 'eng'},
      {
        'streamType': 3,
        'id': 3,
        'languageCode': 'deu',
        'codec': 'srt',
        'default': true,
        'displayTitle': 'Deutsch (SRT)',
      },
      {'streamType': 3, 'id': 4, 'languageCode': 'deu', 'codec': 'pgs'},
      {'streamType': 3, 'id': 5, 'languageCode': 'eng', 'codec': 'pgs'},
    ], const PlexFileInfoStreamReader());
    expect([for (final track in streams.subtitleTracks) track.forced], [true, false, false]);
  });
}
