import 'dart:io';

/// Custom fork: replaces the portable Windows build with a downloaded zip.
///
/// Plezy cannot overwrite its own running files, so a PowerShell script waits
/// for it to exit, swaps the files and starts Plezy again. A small window shows
/// each step and stays open on an error; the console itself is hidden. Only
/// uses dart:io, so it can be tried out without the app.
class WindowsUpdateInstaller {
  WindowsUpdateInstaller({
    required this.zip,
    required this.exe,
    this.startMode = ProcessStartMode.normal,
    this.startTimeout = const Duration(seconds: 30),
  });

  final File zip;

  /// Full path of the running executable; its folder is replaced.
  final String exe;

  /// Not `detached`: that gives PowerShell no console at all, and it then ends
  /// without running the script.
  final ProcessStartMode startMode;
  final Duration startTimeout;

  static String _inTemp(String directory, String name) => '$directory${Platform.pathSeparator}$name';

  /// Left behind when the swap failed; read and removed at the next start.
  static File failureFile(String directory) => File(_inTemp(directory, 'plezy-custom-update-error.txt'));

  /// Starts the script and returns once it is really running. The caller has
  /// to exit right after. Throws, with the app untouched, when it cannot work.
  Future<void> start() async {
    final temp = zip.parent.path;
    final dest = File(exe).parent.path;

    final probe = File(_inTemp(dest, '.plezy-update-probe'));
    try {
      await probe.writeAsString('');
      await probe.delete();
    } on FileSystemException {
      throw Exception('Keine Schreibrechte im Ordner $dest');
    }

    final failure = failureFile(temp);
    if (await failure.exists()) await failure.delete();
    final running = File(_inTemp(temp, 'plezy-custom-update-running.txt'));
    if (await running.exists()) await running.delete();
    final script = File(_inTemp(temp, 'plezy-custom-update.ps1'));
    await script.writeAsString(_script);

    await Process.start('powershell.exe', [
      '-NoProfile',
      '-NonInteractive',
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
      '-Running',
      running.path,
      '-Failure',
      failure.path,
    ], mode: startMode);

    final waited = Stopwatch()..start();
    while (!await running.exists()) {
      if (waited.elapsed > startTimeout) throw Exception('Das Update-Skript ist nicht gestartet');
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  // ASCII only: Windows PowerShell reads a file without BOM as ANSI.
  static const String _script = r'''
param([int]$ProcId, [string]$Zip, [string]$Dest, [string]$Exe, [string]$Running, [string]$Failure)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('plezy-update-' + [guid]::NewGuid())
$logFile = [IO.Path]::ChangeExtension($PSCommandPath, '.log')
$form = $null
$box = $null
$failed = $false

# Keeps the window painted and movable while the script works.
function Pump { if ($script:form) { [Windows.Forms.Application]::DoEvents() } }

function Log([string]$Text) {
  $line = (Get-Date -Format 'HH:mm:ss') + '  ' + $Text
  try { [IO.File]::AppendAllText($script:logFile, $line + "`r`n") } catch {}
  if ($script:box) { $script:box.AppendText($line + "`r`n") }
  Pump
}

# Hold the process before Plezy is told to exit, so its id cannot be reused.
$app = Get-Process -Id $ProcId -ErrorAction SilentlyContinue
try { [IO.File]::WriteAllText($logFile, '') } catch {}
[IO.File]::WriteAllText($Running, 'running')

# The window only informs; the update also runs without it.
try {
  Add-Type -AssemblyName System.Windows.Forms, System.Drawing
  $form = New-Object Windows.Forms.Form
  $form.Text = 'Plezy Update'
  $form.ClientSize = New-Object Drawing.Size 520, 220
  $form.StartPosition = 'CenterScreen'
  $form.TopMost = $true
  $form.BackColor = [Drawing.Color]::FromArgb(24, 24, 24)
  $form.Padding = New-Object Windows.Forms.Padding 12
  $box = New-Object Windows.Forms.TextBox
  $box.Multiline = $true
  $box.ReadOnly = $true
  $box.Dock = 'Fill'
  $box.BorderStyle = 'None'
  $box.ScrollBars = 'Vertical'
  $box.BackColor = $form.BackColor
  $box.ForeColor = [Drawing.Color]::White
  $box.Font = New-Object Drawing.Font 'Consolas', 10
  $form.Controls.Add($box)
  $form.Show()
  Pump
} catch {
  $form = $null
  $box = $null
}

try {
  Log 'Warte, bis Plezy beendet ist ...'
  if ($app) {
    for ($i = 0; $i -lt 50 -and -not $app.HasExited; $i++) {
      Start-Sleep -Milliseconds 100
      Pump
    }
    if (-not $app.HasExited) {
      Log 'Plezy haengt, wird geschlossen ...'
      $app.Kill()
      [void]$app.WaitForExit(10000)
    }
  }

  Log 'Entpacke neue Version ...'
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  [IO.Compression.ZipFile]::ExtractToDirectory($Zip, $tmp)
  $src = $tmp
  $inner = @(Get-ChildItem -LiteralPath $tmp -Force)
  if ($inner.Count -eq 1 -and $inner[0].PSIsContainer) { $src = $inner[0].FullName }
  if (-not (Test-Path -LiteralPath (Join-Path $src (Split-Path -Leaf $Exe)))) {
    throw ('Zip enthaelt keine ' + (Split-Path -Leaf $Exe))
  }

  Log ('Ersetze Dateien in ' + $Dest + ' ...')
  # A virus scanner may hold a file for a moment.
  for ($try = 1; ; $try++) {
    try {
      # Opened by hand in the meantime, Plezy would lock its files again.
      Get-Process | Where-Object { $_.Path -eq $Exe } | Stop-Process -Force
      Get-ChildItem -LiteralPath $src -Force | Copy-Item -Destination $Dest -Recurse -Force
      break
    } catch {
      if ($try -ge 15) { throw }
      Log ('Versuch ' + $try + ': ' + $_.Exception.Message)
      Start-Sleep -Seconds 1
    }
  }
} catch {
  $failed = $true
  Log ('FEHLER: ' + $_.Exception.Message)
  [IO.File]::WriteAllText($Failure, $_.Exception.Message)
} finally {
  Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $Zip -Force -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $Running -Force -ErrorAction SilentlyContinue
}

Log 'Starte Plezy ...'
try {
  Start-Process -FilePath $Exe -WorkingDirectory $Dest
} catch {
  $failed = $true
  Log ('FEHLER: ' + $_.Exception.Message)
}
if ($failed) {
  Log 'Das Update hat nicht geklappt. Dieses Fenster kann geschlossen werden.'
  while ($form -and $form.Visible) {
    Start-Sleep -Milliseconds 100
    Pump
  }
} else {
  Log 'Fertig.'
  Start-Sleep -Seconds 2
}
''';
}
