import '../media/media_display_criteria.dart';

/// Custom fork: the option of the TV build's own libmpv (`custom/mpv-tv`) that
/// decides whether the picture waits for the audio output. Opening it and
/// starting it holds up a Fire TV for 50 ms to a second.
const soundOpeningOption = 'audio-open-async';

/// mpv's option to do without the second picture. Normally the first decoded
/// one waits for it, only to learn how long it lasts: measured at 80 to 190 ms
/// on a Fire TV whenever the decoder hands them out one by one.
const pictureLookaheadOption = 'video-latency-hacks';

/// Whether the first picture goes out without the second. Only with
/// `after-video`: mpv then no longer says when the picture is shown, and only
/// there does its word of the finished start follow at once.
bool firstPictureGoesAlone(String? soundOpeningMode) => soundOpeningMode == 'after-video';

/// The value of [soundOpeningOption] for the next file: `no` waits as mpv always did. Otherwise the
/// picture runs and the sound joins it: `yes` opens the output beside the
/// decoder, `after-video` not until the first picture is there.
String soundOpening({required bool pictureFirst, bool isLive = false, MediaDisplayCriteria? video}) {
  if (!pictureFirst || isLive) return 'no';
  // The decoder has enough to do with these, and both need the HDMI output.
  final large = (video?.width ?? 0) > 1920 || (video?.height ?? 0) > 1088;
  return large || (video?.isHdr ?? false) ? 'after-video' : 'yes';
}
