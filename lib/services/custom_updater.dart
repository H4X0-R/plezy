import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../utils/app_logger.dart';
import '../utils/dialogs.dart';
import '../utils/snackbar_helper.dart';

/// Custom fork: build number and flavor, injected by the custom workflow.
const int customBuildNumber = int.fromEnvironment('CUSTOM_BUILD');
const String customFlavor = String.fromEnvironment('CUSTOM_FLAVOR');

/// Home server that mirrors the builds (only reachable at home).
const String customUpdateBase = 'http://10.1.1.3:8099';

/// Custom fork: "new version available" from the home server.
///
/// Runs once per app start, entirely in the background: nothing waits for
/// it, so devices outside the home network start exactly as fast as before.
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

  /// Fire-and-forget; safe to call on every start.
  static void checkInBackground(GlobalKey<NavigatorState> navigatorKey) {
    if (_started) return;
    _started = true;
    final key = _platformKey;
    if (customBuildNumber <= 0 || key == null) return;
    unawaited(
      _check(navigatorKey, key).catchError((Object e) {
        appLogger.d('Custom update check skipped: $e');
      }),
    );
  }

  static Future<void> _check(GlobalKey<NavigatorState> navigatorKey, String key) async {
    // Let startup (profile picker, first frames) settle first.
    await Future<void>.delayed(const Duration(seconds: 4));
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
    if (!confirmed) return;

    final progressCtx = navigatorKey.currentContext;
    if (progressCtx != null && progressCtx.mounted) {
      showAppSnackBar(progressCtx, 'Update wird geladen…', duration: const Duration(seconds: 30));
    }

    try {
      final downloaded = await _download(Uri.parse('$customUpdateBase/$file'), file, sha256Hex);
      if (Platform.isAndroid) {
        final ok = await _channel.invokeMethod<bool>('installApk', {'path': downloaded.path}) ?? false;
        if (!ok) throw Exception('Installer konnte nicht geöffnet werden');
      } else if (Platform.isWindows) {
        await _installWindows(downloaded);
      }
    } catch (e, st) {
      appLogger.e('Custom update failed', error: e, stackTrace: st);
      final errCtx = navigatorKey.currentContext;
      if (errCtx != null && errCtx.mounted) showErrorSnackBar(errCtx, 'Update fehlgeschlagen: $e');
    }
  }

  static Future<File> _download(Uri url, String fileName, String? sha256Hex) async {
    final dir = await getTemporaryDirectory();
    final target = File('${dir.path}${Platform.pathSeparator}$fileName');
    final partial = File('${target.path}.part');
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final response = await (await client.getUrl(url)).close();
      if (response.statusCode != 200) throw HttpException('HTTP ${response.statusCode}', uri: url);
      final sink = partial.openWrite();
      await response.pipe(sink);
    } finally {
      client.close(force: true);
    }
    if (sha256Hex != null && sha256Hex.isNotEmpty) {
      final digest = await sha256.bind(partial.openRead()).first;
      if (digest.toString().toLowerCase() != sha256Hex.toLowerCase()) {
        await partial.delete();
        throw Exception('Prüfsumme stimmt nicht');
      }
    }
    if (await target.exists()) await target.delete();
    return partial.rename(target.path);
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
