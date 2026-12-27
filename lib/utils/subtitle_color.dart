/// mpv's OPT_COLOR parser accepts only #RRGGBB / #AARRGGBB (plus r/g/b/a
/// floats). The stored subtitle colours are free-form strings, so a legacy,
/// tampered or foreign value (named colour, 3-digit hex, ARGB-int text) makes
/// mpv refuse the write with MPV_ERROR_PROPERTY_FORMAT. Sanitized here so a
/// bad preference degrades to the default colour instead of failing playback.
String sanitizedSubtitleColor(String value, String fallback) {
  final cleaned = value.replaceFirst('#', '').toUpperCase();
  if (RegExp(r'^[0-9A-F]{6}([0-9A-F]{2})?$').hasMatch(cleaned)) {
    return '#$cleaned';
  }
  return fallback;
}
