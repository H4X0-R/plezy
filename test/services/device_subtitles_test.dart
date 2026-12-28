import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/media/media_backend.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/media/media_source_info.dart';
import 'package:plezy/mpv/mpv.dart';
import 'package:plezy/services/device_subtitles.dart';
import 'package:plezy/services/playback_subtitle_resolver.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/services/subtitle_preference.dart';
import 'package:plezy/services/track_selection_service.dart';

import '../test_helpers/media_items.dart';
import '../test_helpers/prefs.dart';

MediaSubtitleTrack _row(int id, String language, {String? title, bool selected = false, bool external = false}) =>
    MediaSubtitleTrack(
      id: id,
      languageCode: language,
      codec: 'srt',
      title: title,
      selected: selected,
      forced: false,
      external: external,
      key: external ? '/library/streams/$id' : null,
    );

void main() {
  setUp(() async {
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    await SettingsService.getInstance();
  });
  tearDown(SettingsService.resetForTesting);

  void remember(String? choice) => DeviceSubtitles.remember(
    choice == null ? SubtitleTrack.off : SubtitleTrack(id: '1', language: choice, title: 'Full'),
  );

  final forced = _row(1, 'ger', title: 'forced', selected: true);
  final german = _row(2, 'ger');
  final english = _row(3, 'eng');
  final loaded = _row(4, 'ger', external: true);

  test('keeps what was picked, but not one for the foreign parts only', () {
    expect(DeviceSubtitles.choice, isNull);
    remember('ger');
    expect(DeviceSubtitles.choice, 'de');
    DeviceSubtitles.remember(const SubtitleTrack(id: '2', language: 'eng', title: 'Forced'));
    DeviceSubtitles.remember(const SubtitleTrack(id: '3', title: 'Full'));
    expect(DeviceSubtitles.choice, 'de');
    remember('en-US');
    expect(DeviceSubtitles.choice, 'en');
    remember(null);
    expect(DeviceSubtitles.choice, '');
  });

  test('without a choice it is the row of the server, unless that is forced', () {
    expect(DeviceSubtitles.rowFor([forced, german]), isNull);
    expect(DeviceSubtitles.rowFor([german, english.withSelected(true)])?.id, 3);
    expect(DeviceSubtitles.rowFor([german]), isNull);
  });

  test('on stays on: chosen by the server, then from the file, then a loaded one', () {
    remember('de');
    expect(DeviceSubtitles.rowFor([forced, loaded, german, english])?.id, 2);
    expect(DeviceSubtitles.rowFor([german, loaded.withSelected(true)])?.id, 4);
    expect(DeviceSubtitles.rowFor([german, english.withSelected(true)])?.id, 2);
    expect(DeviceSubtitles.rowFor([forced, loaded, english])?.id, 4);
    // None in the language: rather the other one than none.
    expect(DeviceSubtitles.rowFor([forced, english])?.id, 3);
    expect(DeviceSubtitles.rowFor([forced, _row(5, 'fre')]), isNull);
  });

  test('off stays off whatever the server chose', () {
    remember(null);
    expect(DeviceSubtitles.rowFor([german.withSelected(true)]), isNull);
    expect(DeviceSubtitles.nativeFor(const [SubtitleTrack(id: '1', language: 'ger', isDefault: true)]), isNull);
  });

  test('picks among the tracks of the player alike', () {
    const tracks = [
      SubtitleTrack.auto,
      SubtitleTrack.off,
      SubtitleTrack(id: '1', language: 'ger', isForced: true, isDefault: true),
      SubtitleTrack(id: '2', language: 'ger', isExternal: true),
      SubtitleTrack(id: '3', language: 'ger'),
    ];
    expect(DeviceSubtitles.nativeFor(tracks), isNull);
    remember('de');
    expect(DeviceSubtitles.nativeFor(tracks)?.id, '3');
  });

  test('takes only the remembered language along to another video', () {
    SubtitlePreference track(String language, [String? title]) =>
        SubtitlePreference.track(SubtitleTrack(id: '7', language: language, title: title));
    expect(DeviceSubtitles.carried(track('ger', 'forced')), isNull);
    expect(DeviceSubtitles.carried(track('ger')), isA<SubtitleIntentPreference>());
    expect(DeviceSubtitles.carried(const SubtitlePreference.off()), const SubtitlePreference.off());
    remember('de');
    expect(DeviceSubtitles.carried(track('ger', 'SDH')), isA<SubtitleIntentPreference>());
    expect(DeviceSubtitles.carried(track('ger', 'forced')), isNull);
    expect(DeviceSubtitles.carried(track('eng')), isNull);
    // This one had none; the next may.
    expect(DeviceSubtitles.carried(const SubtitlePreference.off()), isNull);
  });

  group('when a video opens', () {
    PlaybackSubtitleSelection open(List<MediaSubtitleTrack> rows, [MediaBackend backend = MediaBackend.plex]) =>
        PlaybackSubtitleResolver.resolve(
          metadata: testMediaItem(id: '1', backend: backend, kind: MediaKind.movie),
          mediaInfo: MediaSourceInfo(
            videoUrl: 'https://example.test/video',
            audioTracks: const [],
            subtitleTracks: rows,
            chapters: const [],
          ),
          sidecars: const [],
        );

    test('the choice of the device decides, and is not written to the server', () {
      expect(open([forced, german]).isOff, isTrue);
      remember('de');
      final on = open([forced, german, english]);
      expect(on.primarySourceStreamId, 2);
      expect(on.primaryHonorsPreference, isFalse);
      remember(null);
      final off = open([german.withSelected(true)]);
      expect(off.isOff, isTrue);
      expect(off.declinedPreference, isNull);
    });

    test('a pick for this video goes before it', () {
      remember(null);
      final service = TrackSelectionService(
        metadata: testMediaItem(id: '1', backend: MediaBackend.plex, kind: MediaKind.movie),
      );
      const track = SubtitleTrack(id: '1', language: 'ger', isForced: true);
      expect(service.selectSubtitleTrack(const [track], const SubtitlePreference.track(track), null)?.track.id, '1');
      expect(service.selectSubtitleTrack(const [track], null, null)?.track.id, SubtitleTrack.off.id);
    });

    test('other servers keep their own rules', () {
      remember(null);
      expect(open([german.withSelected(true)], MediaBackend.jellyfin).primarySourceStreamId, 2);
    });
  });
}
