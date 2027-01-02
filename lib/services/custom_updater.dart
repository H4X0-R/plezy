import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../utils/app_logger.dart';
import '../utils/dialogs.dart';
import '../utils/snackbar_helper.dart';
import '../widgets/custom_update_progress_dialog.dart';
import 'custom_update_download.dart';
import 'windows_update_installer.dart';

/// Custom fork: build number and flavor, injected by the custom workflow.
const int customBuildNumber = int.fromEnvironment('CUSTOM_BUILD');
const String customFlavor = String.fromEnvironment('CUSTOM_FLAVOR');

/// Home server that mirrors the builds (only reachable at home).
const String customUpdateBase = 'http://10.1.1.3:8099';

/// Custom fork: "new version available" from the home server.
///
/// Runs at app start and on manual refreshes, entirely in the background:
/// nothing waits for it, so devices outside the home network start exactly as fast as before.
/// When the server is unreachable the check just ends silently.
class CustomUpdater {
  CustomUpdater._();

  static const _channel = MethodChannel('plezy/custom_updater');
  static bool _started = false;

  static String? get _platformKey {
    if (Platform.isWindows) return 'windows';
    if (Platform.isAndroid && (customFlavor == 'phone' || customFlavor == 'tv')) return customFlavor;
    return null;
  }

  /// After "Später", a refresh that came by itself does not ask again for this
  /// long. One by hand always does.
  static const _askAgainAfter = Duration(minutes: 30);

  static GlobalKey<NavigatorState>? _navigatorKey;
  static bool _running = false;
  static DateTime? _declinedAt;

  /// Fire-and-forget; safe to call on every start.
  static void checkInBackground(GlobalKey<NavigatorState> navigatorKey) {
    if (_started) return;
    _started = true;
    _navigatorKey = navigatorKey;
    // Let startup (profile picker, first frames) settle first.
    _startCheck(delay: const Duration(seconds: 4));
  }

  /// Called with every check on a refresh, which does nothing in tests.
  @visibleForTesting
  static VoidCallback? debugOnRefresh;

  /// Fire-and-forget check when a page is refreshed, [byHand] or after Plezy
  /// was away for a while.
  static void checkOnRefresh({bool byHand = true}) {
    debugOnRefresh?.call();
    final declinedAt = _declinedAt;
    if (!byHand && declinedAt != null && DateTime.now().difference(declinedAt) < _askAgainAfter) return;
    _startCheck();
  }

  static void _startCheck({Duration delay = Duration.zero}) {
    final navigatorKey = _navigatorKey;
    final key = _platformKey;
    if (_running || navigatorKey == null || customBuildNumber <= 0 || key == null) return;
    _running = true;
    unawaited(
      Future<void>.delayed(delay)
          .then((_) => _check(navigatorKey, key))
          .catchError((Object e) {
            appLogger.d('Custom update check skipped: $e');
          })
          .whenComplete(() => _running = false),
    );
  }

  static Future<void> _check(GlobalKey<NavigatorState> navigatorKey, String key) async {
    await _reportFailedInstall(navigatorKey);
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    Map<String, dynamic> entry;
    try {
      final request = await client.getUrl(Uri.parse('$customUpdateBase/version.json'));
      final response = await request.close().timeout(const Duration(seconds: 10));
      if (response.statusCode != 200) return;
      final body = await response.transform(utf8.decoder).join();
      final json = jsonDecode(body);
      if (json is! Map<String, dynamic> || json[key] is! Map<String, dynamic>) return;
      entry = json[key] as Map<String, dynamic>;
    } finally {
      client.close(force: true);
    }

    final remoteBuild = (entry['build'] as num?)?.toInt() ?? 0;
    final file = entry['file'] as String?;
    final sha256Hex = entry['sha256'] as String?;
    if (file == null) return;

    final job = CustomUpdateDownload(
      url: Uri.parse('$customUpdateBase/$file'),
      directory: await getTemporaryDirectory(),
      serverFile: file,
      build: remoteBuild,
      sha256Hex: sha256Hex,
      expectedSize: (entry['size'] as num?)?.toInt(),
      fastSha256: Platform.isAndroid ? (path) => _channel.invokeMethod<String>('sha256', {'path': path}) : null,
    );
    if (remoteBuild <= customBuildNumber) {
      await job.cleanUp(all: true);
      return;
    }
    final ready = await job.isReady();
    appLogger.i('Custom update available: build $remoteBuild (installed $customBuildNumber)');

    final ctx = navigatorKey.currentContext;
    if (ctx == null || !ctx.mounted) return;
    final confirmed = await showConfirmDialog(
      ctx,
      title: 'Neue Version verfügbar',
      message: ready
          ? 'Build $remoteBuild ist schon geladen (installiert: $customBuildNumber). Jetzt installieren?'
          : 'Auf deinem Server liegt Build $remoteBuild (installiert: $customBuildNumber). Jetzt aktualisieren?',
      confirmText: ready ? 'Installieren' : 'Jetzt aktualisieren',
      cancelText: 'Später',
    );
    if (!confirmed) {
      _declinedAt = DateTime.now();
      return;
    }

    final closeDialog = ready ? () {} : _showProgressDialog(navigatorKey, job);

    try {
      final File downloaded;
      try {
        downloaded = await job.run();
      } finally {
        closeDialog();
      }
      if (Platform.isAndroid) {
        await _installAndroid(navigatorKey, downloaded, remoteBuild);
      } else if (Platform.isWindows) {
        await _installWindows(downloaded);
      }
    } on CustomUpdateCancelled {
      appLogger.i('Custom update cancelled by user');
    } catch (e, st) {
      appLogger.e('Custom update failed', error: e, stackTrace: st);
      final errCtx = navigatorKey.currentContext;
      if (errCtx != null && errCtx.mounted) showErrorSnackBar(errCtx, 'Update fehlgeschlagen: $e');
    }
  }

  /// Shows the progress dialog and returns a function that closes exactly this
  /// dialog. The function may be called any number of times.
  static VoidCallback _showProgressDialog(GlobalKey<NavigatorState> navigatorKey, CustomUpdateDownload job) {
    final navigator = navigatorKey.currentState;
    if (navigator == null || !navigator.mounted) return () {};

    late final DialogRoute<void> route;
    void close() {
      // Remove the exact route: something else may be on top of it by now.
      if (navigator.mounted && route.isActive) navigator.removeRoute(route);
    }

    route = DialogRoute<void>(
      context: navigator.context,
      barrierDismissible: false,
      builder: (_) => CustomUpdateProgressDialog(
        progress: job.progress,
        onCancel: () {
          job.cancel();
          close();
        },
      ),
    );
    unawaited(navigator.push(route));
    return close;
  }

  /// Android: opens the system dialog. Plezy is replaced and restarted when it
  /// is confirmed. The dialog below waits behind it, so that one press asks
  /// again when it was cancelled or did not come.
  static Future<void> _installAndroid(GlobalKey<NavigatorState> navigatorKey, File apk, int build) async {
    while (true) {
      final ok = await _channel.invokeMethod<bool>('installApk', {'path': apk.path}) ?? false;
      if (!ok) throw Exception('Installer konnte nicht geöffnet werden');
      final ctx = navigatorKey.currentContext;
      if (ctx == null || !ctx.mounted) return;
      final again = await showConfirmDialog(
        ctx,
        title: 'Update ist geladen',
        message: 'Build $build liegt bereit. Kam kein Fenster zum Installieren, drücke auf „Installieren“.',
        confirmText: 'Installieren',
        cancelText: 'Später',
      );
      if (again) continue;
      _declinedAt = DateTime.now();
      return;
    }
  }

  /// Windows: a script swaps the files once Plezy has exited, then restarts it.
  static Future<void> _installWindows(File zip) async {
    await WindowsUpdateInstaller(zip: zip, exe: Platform.resolvedExecutable).start();
    exit(0);
  }

  /// Windows: tells why the last file swap failed (Plezy was closed by then).
  static Future<void> _reportFailedInstall(GlobalKey<NavigatorState> navigatorKey) async {
    if (!Platform.isWindows) return;
    try {
      final file = WindowsUpdateInstaller.failureFile((await getTemporaryDirectory()).path);
      if (!await file.exists()) return;
      final reason = (await file.readAsString()).trim();
      await file.delete();
      appLogger.e('Custom update could not be installed: $reason');
      final ctx = navigatorKey.currentContext;
      if (ctx != null && ctx.mounted) showErrorSnackBar(ctx, 'Update fehlgeschlagen: $reason');
    } catch (e) {
      appLogger.d('Could not read update result: $e');
    }
  }
}
