import '../utils/subtitle_color.dart';
import '../utils/stream_buffer_sizing.dart';
import 'settings_service.dart';

/// What a film played as it is needs of the connection, as mpv's own options.
/// The player page writes the same; see `_applyNetworkStreamTuning`.
const directPlayReconnect =
    'reconnect=1,reconnect_on_network_error=1,reconnect_on_http_error=503,'
    'reconnect_streamed=1,reconnect_delay_max=600';
const directPlayTimeout = '60';

/// Custom fork: options of the TV build's own libmpv (`custom/mpv-tv`) for the
/// start of a file. Setting up the subtitles held the first picture back by
/// 20 to 130 ms on a Fire TV; they now join the running one. And the place to
/// go on from is looked up while the decoders are still being opened.
const startPresets = [('sub-open-async', 'yes'), ('start-seek-early', 'yes')];

/// Custom fork: the mpv options a spare player on a TV is given while it
/// waits, so the page finds them done; see [SparePlayer].
///
/// These are the writes the player page makes for every video, in its order.
/// The page still makes each of them, and only one with the same value is left
/// out, so a line that is missing or out of date here costs time and nothing
/// else. Left to the page: what depends on the video, on the connected screen
/// or on the audio output, and options the page does not always write.
List<(String, String)> playerPresets(SettingsService settings) {
  final backgroundOpacity = (settings.read(SettingsService.subtitleBackgroundOpacity) * 255 / 100).toInt();
  final backgroundColor = sanitizedSubtitleColor(
    settings.read(SettingsService.subtitleBackgroundColor),
    SettingsService.subtitleBackgroundColor.defaultValue,
  ).replaceFirst('#', '');
  final int maxVolume = settings.read(SettingsService.maxVolume);
  final double volume = settings.read(SettingsService.volume).clamp(0.0, maxVolume.toDouble());
  final hysteresis = demuxerHysteresisSecs(
    uncachedLocalFile: false,
    customMpvConfig: SettingsService.parseMpvConfigText(settings.read(SettingsService.mpvConfigText)),
  );
  return [
    // The first three have the core write its decoder options, once each.
    ('dv-conversion-mode', settings.read(SettingsService.dvConversionMode).nativeValue),
    ('hdr-sdr-conversion', settings.read(SettingsService.hdrSdrConversion).nativeValue),
    ('dolby-vision-output', settings.read(SettingsService.disableDolbyVision) ? 'no' : 'yes'),
    if (hysteresis != null) ('demuxer-hysteresis-secs', hysteresis),
    ('stream-lavf-o', directPlayReconnect),
    ('network-timeout', directPlayTimeout),
    ('demuxer-lavf-o', ''),
    ('sub-ass', 'yes'),
    ('msg-level', settings.read(SettingsService.enableDebugLogging) ? 'all=debug,ffmpeg/video=warn' : 'all=error'),
    ('hwdec', settings.read(SettingsService.enableHardwareDecoding) ? 'mediacodec,mediacodec-copy' : 'no'),
    ('sub-font-size', settings.read(SettingsService.subtitleFontSize).toString()),
    (
      'sub-color',
      sanitizedSubtitleColor(
        settings.read(SettingsService.subtitleTextColor),
        SettingsService.subtitleTextColor.defaultValue,
      ),
    ),
    ('sub-border-size', settings.read(SettingsService.subtitleBorderSize).toString()),
    (
      'sub-border-color',
      sanitizedSubtitleColor(
        settings.read(SettingsService.subtitleBorderColor),
        SettingsService.subtitleBorderColor.defaultValue,
      ),
    ),
    ('sub-bold', settings.read(SettingsService.subtitleBold) ? 'yes' : 'no'),
    ('sub-italic', settings.read(SettingsService.subtitleItalic) ? 'yes' : 'no'),
    ('sub-back-color', '#${backgroundOpacity.toRadixString(16).padLeft(2, '0').toUpperCase()}$backgroundColor'),
    ('sub-ass-override', settings.read(SettingsService.subAssOverride).name),
    ('sub-ass-video-aspect-override', '1'),
    ('sub-pos', settings.read(SettingsService.subtitlePosition).toString()),
    ('sub-use-margins', settings.read(SettingsService.subtitleUseMargins) ? 'yes' : 'no'),
    ('volume-max', maxVolume.toString()),
    ('volume', volume.toString()),
    ...startPresets,
  ];
}
