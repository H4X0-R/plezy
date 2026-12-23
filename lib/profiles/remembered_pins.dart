import 'package:shared_preferences/shared_preferences.dart';

/// Custom fork: device-local "remember PIN" for protected profiles.
///
/// After a PIN was entered successfully the user is asked once whether this
/// device should remember it. A remembered PIN is used instead of the PIN
/// dialog; if it stops working (PIN changed) it is dropped and the dialog
/// comes back. Nothing leaves the device.
class RememberedPins {
  RememberedPins._();

  static const _pinPrefix = 'custom_remembered_pin_';
  static const _declinedPrefix = 'custom_pin_remember_declined_';

  /// Shows the "remember this PIN?" question. Set once at app start.
  static Future<bool> Function(String displayName)? askToRemember;

  static Future<String?> pinFor(String key) async {
    final prefs = await SharedPreferences.getInstance();
    final value = prefs.getString('$_pinPrefix$key');
    return (value == null || value.isEmpty) ? null : value;
  }

  static Future<void> forget(String key) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('$_pinPrefix$key');
  }

  /// Ask whether to remember [pin] for [key], unless the user already said
  /// no for this profile on this device.
  static Future<void> offerToRemember(String key, String pin, String displayName) async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool('$_declinedPrefix$key') == true) return;
    final ask = askToRemember;
    if (ask == null) return;
    final remember = await ask(displayName);
    if (remember) {
      await prefs.setString('$_pinPrefix$key', pin);
    } else {
      await prefs.setBool('$_declinedPrefix$key', true);
    }
  }

  static Future<bool> hasAny() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getKeys().any((k) => k.startsWith(_pinPrefix) || k.startsWith(_declinedPrefix));
  }

  /// Forget every remembered PIN and every "don't ask again" answer.
  static Future<void> forgetAll() async {
    final prefs = await SharedPreferences.getInstance();
    final keys = prefs.getKeys().where((k) => k.startsWith(_pinPrefix) || k.startsWith(_declinedPrefix)).toList();
    for (final key in keys) {
      await prefs.remove(key);
    }
  }
}
