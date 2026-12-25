import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../utils/app_logger.dart';
import '../utils/dialogs.dart';
import '../utils/snackbar_helper.dart';
import '../widgets/custom_update_progress_dialog.dart';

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

  /// After "Später", a manual refresh does not ask again for this long.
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

  /// Fire-and-forget check when the user refreshes a page by hand.
  static void checkOnRefresh() {
    final declinedAt = _declinedAt;
    if (declinedAt != null && DateTime.now().difference(declinedAt) < _askAgainAfter) return;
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
    if (file == null || remoteBuild <= customBuildNumber) return;
    appLogger.i('Custom update available: build $remoteBuild (installed $customBuildNumber)');

    final ctx = navigatorKey.currentContext;
    if (ctx == null || !ctx.mounted) return;
    final confirmed = await showConfirmDialog(
      ctx,
      title: 'Neue Version verfügbar',
      message: 'Auf deinem Server liegt Build $remoteBuild (installiert: $customBuildNumber). Jetzt aktualisieren?',
      confirmText: 'Jetzt aktualisieren',
      cancelText: 'Später',
    );
    if (!confirmed) {
      _declinedAt = DateTime.now();
      return;
    }

    final job = _UpdateDownload(
      url: Uri.parse('$customUpdateBase/$file'),
      fileName: file,
      sha256Hex: sha256Hex,
      expectedSize: (entry['size'] as num?)?.toInt(),
    );
    final closeDialog = _showProgressDialog(navigatorKey, job);

    try {
      final File downloaded;
      try {
        downloaded = await job.run();
      } finally {
        closeDialog();
      }
      if (Platform.isAndroid) {
        final ok = await _channel.invokeMethod<bool>('installApk', {'path': downloaded.path}) ?? false;
        if (!ok) throw Exception('Installer konnte nicht geöffnet werden');
      } else if (Platform.isWindows) {
        await _installWindows(downloaded);
      }
    } on _UpdateCancelled {
      appLogger.i('Custom update cancelled by user');
    } catch (e, st) {
      appLogger.e('Custom update failed', error: e, stackTrace: st);
      final errCtx = navigatorKey.currentContext;
      if (errCtx != null && errCtx.mounted) showErrorSnackBar(errCtx, 'Update fehlgeschlagen: $e');
    }
  }

  /// Shows the progress dialog and returns a function that closes exactly this
  /// dialog. The function may be called any number of times.
  static VoidCallback _showProgressDialog(GlobalKey<NavigatorState> navigatorKey, _UpdateDownload job) {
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

  /// Windows: a hidden PowerShell script waits for Plezy to exit, unpacks the
  /// zip over the install folder and starts Plezy again.
  static Future<void> _installWindows(File zip) async {
    final exe = Platform.resolvedExecutable;
    final dest = File(exe).parent.path;
    final script = File('${zip.parent.path}${Platform.pathSeparator}plezy-custom-update.ps1');
    await script.writeAsString(r'''
param([int]$ProcId, [string]$Zip, [string]$Dest, [string]$Exe)
$ErrorActionPreference = 'Stop'
try { Wait-Process -Id $ProcId -Timeout 60 -ErrorAction SilentlyContinue } catch {}
Start-Sleep -Milliseconds 800
$tmp = Join-Path $env:TEMP ("plezy-update-" + [guid]::NewGuid())
try {
  Expand-Archive -LiteralPath $Zip -DestinationPath $tmp -Force
  $src = $tmp
  $inner = @(Get-ChildItem -LiteralPath $tmp)
  if ($inner.Count -eq 1 -and $inner[0].PSIsContainer) { $src = $inner[0].FullName }
  Copy-Item -Path (Join-Path $src '*') -Destination $Dest -Recurse -Force
} finally {
  Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $Zip -Force -ErrorAction SilentlyContinue
}
Start-Process -FilePath $Exe -WorkingDirectory $Dest
''');
    await Process.start(
      'powershell.exe',
      [
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        '-WindowStyle',
        'Hidden',
        '-File',
        script.path,
        '-ProcId',
        '$pid',
        '-Zip',
        zip.path,
        '-Dest',
        dest,
        '-Exe',
        exe,
      ],
      mode: ProcessStartMode.detached,
    );
    exit(0);
  }
}

class _UpdateCancelled implements Exception {
  const _UpdateCancelled();
}

/// One cancellable download with progress and checksum verification.
class _UpdateDownload {
  _UpdateDownload({required this.url, required this.fileName, this.sha256Hex, this.expectedSize});

  /// No data for this long counts as a failed download.
  static const _stallTimeout = Duration(seconds: 30);
  static const _progressInterval = Duration(milliseconds: 100);
  static const _writeBufferSize = 1024 * 1024;

  final Uri url;
  final String fileName;
  final String? sha256Hex;

  /// Size from version.json, used when the server sends no Content-Length.
  final int? expectedSize;

  final ValueNotifier<CustomUpdateProgress> progress = ValueNotifier(const CustomUpdateProgress());
  final HttpClient _client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  bool _cancelled = false;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    // Aborts a pending request or a running transfer right away.
    _client.close(force: true);
  }

  void _throwIfCancelled() {
    if (_cancelled) throw const _UpdateCancelled();
  }

  Future<File> run() async {
    final dir = await getTemporaryDirectory();
    final target = File('${dir.path}${Platform.pathSeparator}$fileName');
    final partial = File('${target.path}.part');
    try {
      await _transfer(partial);
      _throwIfCancelled();
      await _verify(partial);
      _throwIfCancelled();
      if (await target.exists()) await target.delete();
      return await partial.rename(target.path);
    } catch (_) {
      try {
        if (await partial.exists()) await partial.delete();
      } catch (e) {
        appLogger.d('Could not delete partial update: $e');
      }
      // Closing the client surfaces as a network error; report the real cause.
      _throwIfCancelled();
      rethrow;
    } finally {
      _client.close(force: true);
    }
  }

  Future<void> _transfer(File partial) async {
    _throwIfCancelled();
    final request = await _client.getUrl(url).timeout(_stallTimeout);
    final response = await request.close().timeout(_stallTimeout);
    if (response.statusCode != 200) throw HttpException('HTTP ${response.statusCode}', uri: url);

    final total = response.contentLength > 0 ? response.contentLength : expectedSize;
    var received = 0;
    progress.value = CustomUpdateProgress(totalBytes: total);

    final sinceUpdate = Stopwatch()..start();
    final buffer = BytesBuilder(copy: false);
    final output = await partial.open(mode: FileMode.write);
    try {
      await for (final chunk in response.timeout(_stallTimeout)) {
        _throwIfCancelled();
        received += chunk.length;
        buffer.add(chunk);
        if (buffer.length >= _writeBufferSize) await output.writeFrom(buffer.takeBytes());
        if (sinceUpdate.elapsed >= _progressInterval) {
          sinceUpdate.reset();
          progress.value = CustomUpdateProgress(receivedBytes: received, totalBytes: total);
        }
      }
      if (buffer.isNotEmpty) await output.writeFrom(buffer.takeBytes());
    } finally {
      await output.close();
    }
    progress.value = CustomUpdateProgress(receivedBytes: received, totalBytes: total);
  }

  Future<void> _verify(File partial) async {
    final expected = sha256Hex;
    if (expected == null || expected.isEmpty) return;
    progress.value = CustomUpdateProgress(
      receivedBytes: progress.value.receivedBytes,
      totalBytes: progress.value.totalBytes,
      verifying: true,
    );
    final actual = await _sha256OfFile(partial.path);
    if (actual.toLowerCase() != expected.toLowerCase()) throw Exception('Prüfsumme stimmt nicht');
  }
}

/// Hashes in a background isolate so the UI stays smooth on slow devices.
/// Top level so the closure captures nothing but the path.
Future<String> _sha256OfFile(String path) =>
    Isolate.run(() async => (await sha256.bind(File(path).openRead()).first).toString());
