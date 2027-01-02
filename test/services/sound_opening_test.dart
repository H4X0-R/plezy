import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/media/media_display_criteria.dart';
import 'package:plezy/services/sound_opening.dart';

/// Custom fork: when the audio output opens.
void main() {
  const fullHd = MediaDisplayCriteria(width: 1920, height: 1080, transfer: 'bt709');

  test('the picture runs first unless it is switched off or live', () {
    expect(soundOpening(pictureFirst: true, video: fullHd), 'yes');
    expect(soundOpening(pictureFirst: true), 'yes', reason: 'a transcode, or nothing known');
    expect(soundOpening(pictureFirst: false, video: fullHd), 'no');
    expect(soundOpening(pictureFirst: true, isLive: true), 'no');
  });

  test('a decoder with much to do is left alone until it has a picture', () {
    const uhd = MediaDisplayCriteria(width: 3840, height: 1604, transfer: 'bt709');
    const hdr = MediaDisplayCriteria(width: 1920, height: 1080, transfer: 'smpte2084');
    const dolbyVision = MediaDisplayCriteria(width: 1920, height: 1080, doviProfile: 5);
    for (final video in [uhd, hdr, dolbyVision]) {
      expect(soundOpening(pictureFirst: true, video: video), 'after-video');
    }
    expect(soundOpening(pictureFirst: false, video: uhd), 'no');
  });

  test('the first picture goes out alone only where the sound waits for it', () {
    expect(firstPictureGoesAlone('after-video'), isTrue);
    for (final mode in ['yes', 'no', null]) {
      expect(firstPictureGoesAlone(mode), isFalse, reason: '$mode');
    }
  });

  test('the Android builds have their own player core, made for the AAR in use', () {
    final aar = File('custom/mpv-tv/aar.txt').readAsStringSync().trim();
    expect(File('mpv-build.lock.json').readAsStringSync(), contains(aar), reason: 'see custom/mpv-tv/LIESMICH.md');
    for (final abi in ['armeabi-v7a', 'arm64-v8a']) {
      final core = String.fromCharCodes(File('android/app/src/main/jniLibs/$abi/libmpv.so').readAsBytesSync());
      expect(core.contains(soundOpeningOption), isTrue, reason: abi);
      expect(core.contains(pictureLookaheadOption), isTrue, reason: abi);
      expect(core.contains('start-standby-ready'), isTrue, reason: abi);
      expect(core.contains('(in the background)'), isTrue, reason: abi);
      expect(core.contains('switching to the audio that was read'), isTrue, reason: abi);
    }
  });
}
