// Custom fork: Fire TV autostart / Home-key settings. Only the "tv" Android
// flavor registers the "plezy/tv_launcher" channel; everywhere else
// [FireTvLauncher.isAvailable] is false and the entry stays hidden.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../services/settings_service.dart';
import '../../widgets/app_icon.dart';
import '../../widgets/focusable_list_tile.dart';
import '../../widgets/setting_tile.dart';
import '../../widgets/settings_page.dart';
import '../../widgets/settings_section.dart';

/// Thin wrapper around the TV-only native channel.
class FireTvLauncher {
  FireTvLauncher._();

  static const _channel = MethodChannel('plezy/tv_launcher');
  static Future<bool>? _available;

  /// True only in the TV build on Android.
  static Future<bool> isAvailable() => _available ??= _probe();

  @visibleForTesting
  static void debugSetAvailable(bool? available) => _available = available == null ? null : Future.value(available);

  static Future<bool> _probe() async {
    if (!Platform.isAndroid) return false;
    try {
      await _channel.invokeMethod<Map<Object?, Object?>>('getState');
      return true;
    } on MissingPluginException {
      return false;
    } catch (_) {
      return false;
    }
  }

  static Future<Map<String, Object?>> getState() async {
    final raw = await _channel.invokeMethod<Map<Object?, Object?>>('getState') ?? const {};
    return raw.map((key, value) => MapEntry(key.toString(), value));
  }

  static Future<void> set(String key, bool value) => _channel.invokeMethod('set', {'key': key, 'value': value});

  static Future<void> openFireTvSettings() => _channel.invokeMethod('openFireTvSettings');

  static Future<void> openAccessibilitySettings() => _channel.invokeMethod('openAccessibilitySettings');

  static Future<void> openAmazonHome() => _channel.invokeMethod('openAmazonHome');
}

class FireTvSettingsScreen extends StatefulWidget {
  const FireTvSettingsScreen({super.key});

  @override
  State<FireTvSettingsScreen> createState() => _FireTvSettingsScreenState();
}

class _FireTvSettingsScreenState extends State<FireTvSettingsScreen> with WidgetsBindingObserver {
  Map<String, Object?> _state = const {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _reload();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // Coming back from the system settings may have changed the service state.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _reload();
  }

  Future<void> _reload() async {
    try {
      final state = await FireTvLauncher.getState();
      if (mounted) setState(() => _state = state);
    } catch (_) {}
  }

  bool _flag(String key) => _state[key] == true;

  Future<void> _toggle(String key, bool value) async {
    setState(() => _state = {..._state, key: value});
    try {
      await FireTvLauncher.set(key, value);
    } finally {
      await _reload();
    }
  }

  Widget _switch({required String key, required IconData icon, required String title, required String subtitle}) {
    return FocusableSwitchListTile(
      secondary: AppIcon(icon, fill: 1),
      title: Text(title),
      subtitle: Text(subtitle),
      value: _flag(key),
      onChanged: (value) => _toggle(key, value),
    );
  }

  @override
  Widget build(BuildContext context) {
    final serviceOn = _flag('serviceEnabled');
    final component = _state['serviceComponent']?.toString() ?? '';
    return SettingsPage(
      title: const Text('Fire TV'),
      children: [
        SettingsGroup(
          title: 'Bedienungshilfe',
          children: [
            FocusableListTile(
              leading: AppIcon(serviceOn ? Symbols.check_circle_rounded : Symbols.error_rounded, fill: 1),
              title: Text(serviceOn ? 'Bedienungshilfe ist aktiv' : 'Bedienungshilfe ist nicht aktiv'),
              subtitle: Text(
                serviceOn
                    ? 'Start, Standby und Home-Taste funktionieren.'
                    : 'Ohne sie funktionieren die Schalter unten nicht. Aktivieren per adb: $component',
              ),
              onTap: FireTvLauncher.openAccessibilitySettings,
            ),
          ],
        ),
        SettingsGroup(
          title: 'Verhalten',
          children: [
            _switch(
              key: 'bootStart',
              icon: Symbols.power_settings_new_rounded,
              title: 'Beim Einschalten starten',
              subtitle: 'Öffnet Plezy nach dem Hochfahren.',
            ),
            _switch(
              key: 'afterStandby',
              icon: Symbols.bedtime_rounded,
              title: 'Nach Standby öffnen',
              subtitle: 'Holt Plezy nach dem Aufwachen nach vorne.',
            ),
            _switch(
              key: 'homeRedirect',
              icon: Symbols.home_rounded,
              title: 'Home-Taste öffnet Plezy',
              subtitle: 'Statt des Amazon-Startbildschirms erscheint Plezy.',
            ),
          ],
        ),
        SettingsGroup(
          title: 'Bildschirm',
          children: [
            _switch(
              key: 'keepPicture',
              icon: Symbols.tv_rounded,
              title: 'Logo vom Fernseher verhindern',
              subtitle:
                  'Hält den Fernseher bei stehendem Bild über Home Assistant wach. '
                  'Sein Schutz gegen Einbrennen greift dann nicht.',
            ),
          ],
        ),
        const SettingsGroup(
          title: 'Videostart',
          children: [
            SettingSwitchTile(
              pref: SettingsService.filmStandsBy,
              icon: Symbols.bolt_rounded,
              title: 'Film vorab bereithalten',
              subtitle: 'Der markierte Film ist schon geöffnet und läuft beim Drücken sofort los.',
            ),
            SettingSwitchTile(
              pref: SettingsService.pictureBeforeSound,
              icon: Symbols.speed_rounded,
              title: 'Bild zuerst, Ton dazu',
              subtitle: 'Das Bild läuft sofort los, der Ton setzt kurz danach ein. Aus: Beides beginnt zusammen.',
            ),
          ],
        ),
        SettingsGroup(
          title: 'System',
          children: [
            FocusableListTile(
              leading: const AppIcon(Symbols.settings_rounded, fill: 1),
              title: const Text('Fire-TV-Einstellungen öffnen'),
              subtitle: const Text('Systemeinstellungen des Fire TV'),
              onTap: FireTvLauncher.openFireTvSettings,
            ),
            FocusableListTile(
              leading: const AppIcon(Symbols.tv_rounded, fill: 1),
              title: const Text('Amazon-Startseite öffnen'),
              subtitle: const Text('Home-Taste führt dorthin, bis du wieder in Plezy bist (oder nach Standby).'),
              onTap: FireTvLauncher.openAmazonHome,
            ),
          ],
        ),
      ],
    );
  }
}
