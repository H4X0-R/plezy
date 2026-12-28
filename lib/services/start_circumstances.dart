import 'dart:io' show Platform;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../providers/offline_mode_provider.dart';
import '../utils/app_logger.dart';
import '../utils/device_channel.dart';
import '../utils/platform_detector.dart';
import 'playback_start_trace.dart';

/// Custom fork ("Debug" switch): where and on what a video was started, for
/// the start times. Nothing in here names the owner or the network.

/// "Detailseite" for the page [widget] is, null when it is no page.
String? startPageName(Widget widget) => switch (widget.runtimeType.toString()) {
  'MediaDetailScreen' => 'Detailseite',
  'DiscoverScreen' => 'Startseite',
  'CollectionDetailScreen' => 'Sammlung',
  'HubDetailScreen' => 'Alle anzeigen',
  'LibrariesScreen' => 'Durchsuchen',
  'VideoPlayerScreen' => 'laufendes Video',
  final name when name.endsWith('Screen') && name != 'MainScreen' => name,
  _ => null,
};

/// Notes page, orientation and network at once and the device as soon as it is
/// known.
void noteStartCircumstances(BuildContext context, PlaybackStartTrace trace) {
  final run = trace.run;
  // Holds the first place until the answer is there.
  trace.note('Gerät', _device ?? _deviceType());

  String? page = startPageName(context.widget);
  if (page == null) {
    context.visitAncestorElements((element) {
      page = startPageName(element.widget);
      return page == null;
    });
  }
  final String shape;
  if (PlatformDetector.isDesktopOS()) {
    // How much the picture is scaled decides which shaders it needs.
    final size = MediaQuery.sizeOf(context) * MediaQuery.devicePixelRatioOf(context);
    shape = 'Fenster ${size.width.round()}x${size.height.round()}';
  } else {
    shape = MediaQuery.maybeOrientationOf(context) == Orientation.portrait ? 'Hochformat' : 'Querformat';
  }
  trace.note('Gestartet', [?page, shape, '$run. Start seit App-Öffnung'].join(', '));

  final links = context.read<OfflineModeProvider?>()?.connectivityResults ?? const [];
  trace.note(
    'Netz',
    links.isEmpty
        ? 'unbekannt'
        : links
              .map(
                (link) => switch (link) {
                  ConnectivityResult.wifi => 'WLAN',
                  ConnectivityResult.ethernet => 'LAN-Kabel',
                  ConnectivityResult.mobile => 'Mobilfunk',
                  ConnectivityResult.vpn => 'VPN',
                  _ => link.name,
                },
              )
              .join(' + '),
  );
  if (Platform.isAndroid && PlatformDetector.isTV()) {
    // Decoding 4K takes some hundred megabytes at once. Where they have to be
    // freed first, the picture waits.
    trace.note('Freier Speicher', 'unbekannt');
    _describeMemory().then((memory) {
      if (memory != null) trace.noteOf(run, 'Freier Speicher', memory);
    }).ignore();
  }
  if (_device == null) {
    _describeDevice().then((device) => trace.noteOf(run, 'Gerät', _device = device)).ignore();
  }
}

String? _device;

String _deviceType() {
  if (PlatformDetector.isTV()) return 'Fernseher';
  if (Platform.isAndroid || Platform.isIOS) return 'Handy/Tablet';
  if (Platform.isWindows) return 'Windows-PC';
  return Platform.operatingSystem;
}

Future<String?> _describeMemory() async {
  final signals = await deviceChannel.invokeMapMethod<String, Object?>('getPerformanceSignals');
  final free = signals?['availMemBytes'];
  final total = signals?['totalMemBytes'];
  if (free is! int || total is! int) return null;
  return '${free >> 20} von ${total >> 20} MB${signals?['lowMemory'] == true ? ', knapp' : ''}';
}

Future<String> _describeDevice() async {
  final parts = [_deviceType()];
  try {
    final plugin = DeviceInfoPlugin();
    if (Platform.isAndroid) {
      final info = await plugin.androidInfo;
      parts
        ..add('${info.manufacturer} ${info.model}')
        ..add('Android ${info.version.release} (SDK ${info.version.sdkInt})');
    } else if (Platform.isWindows) {
      final info = await plugin.windowsInfo;
      parts
        ..add('${info.productName} ${info.displayVersion} (${info.buildNumber})')
        ..add('${(info.systemMemoryInMegabytes / 1024).round()} GB RAM');
    }
  } catch (e) {
    appLogger.d('Device not described', error: e);
  }
  parts.add('${Platform.numberOfProcessors} Kerne');
  final view = WidgetsBinding.instance.platformDispatcher.views.firstOrNull;
  if (view != null) {
    final size = view.display.size;
    parts.add('${size.width.round()}x${size.height.round()} @ ${view.display.refreshRate.round()} Hz');
  }
  return parts.join(', ');
}
