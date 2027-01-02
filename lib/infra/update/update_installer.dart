import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'package:pointycastle/export.dart' show SHA256Digest;

import '../../infra/platform/local_files.dart';
import '../../infra/update/update_service.dart';

/// Установка обновления: скачать с проверкой SHA-256, применить, перезапустить.
///
/// * Windows portable zip: распаковка и подмена файлов PS-скриптом после
///   выхода приложения, затем перезапуск.
/// * Linux tar.gz: то же через sh-скрипт с `cp -a --remove-destination`.
/// * Android: системный установщик APK; macOS: монтирование DMG.
/// * Установщики Linux (deb/rpm/AppImage): открыть ссылку в браузере.
class UpdateInstaller {
  UpdateInstaller._();

  /// true - приложение перезапускается само (выход уже сделан).
  /// false - открыли ссылку/установщик, приложение продолжает работать.
  static Future<bool> downloadAndInstall(
    UpdateInfo info, {
    void Function(int received, int total)? onProgress,
    Future<void> Function()? beforeRestart,
  }) async {
    if (info.openInBrowser) {
      await LocalFiles.openUrl(info.downloadUrl);
      return false;
    }

    if (Platform.isWindows) {
      await WindowsUpdateLog.write(
        'Update requested: asset=${info.assetName}; executable=${Platform.resolvedExecutable}; appPid=$pid',
      );
    }
    final dir = await Directory.systemTemp.createTemp('vysh-update-');
    final ext = extensionFromUrl(info.downloadUrl);
    final file = File('${dir.path}${Platform.pathSeparator}vysh_update$ext');

    try {
      if (Platform.isWindows) {
        await WindowsUpdateLog.write('Downloading to ${file.path}');
      }
      await _download(info, file, onProgress);
      if (Platform.isWindows) {
        await WindowsUpdateLog.write(
          'Download complete: ${await file.length()} bytes',
        );
      }

      // Непроверенный файл не применяем.
      await _verifyDownloadedFile(file, info);
      if (Platform.isWindows) {
        await WindowsUpdateLog.write('Download verification complete');
      }

      if (Platform.isWindows && ext == '.zip') {
        return await WindowsZipUpdate.applyPortableZipUpdate(
          zipPath: file.path,
          beforeRestart: beforeRestart,
        );
      }
      if (Platform.isLinux && ext == '.tar.gz') {
        return await LinuxTarUpdate.applyPortable(
          archive: file.path,
          beforeRestart: beforeRestart,
        );
      }

      // Android: системный диалог пакетного установщика
      // «Обновить это приложение?» после скачивания с прогрессом.
      if (Platform.isAndroid && ext == '.apk') {
        await LocalFiles.installApk(file.path);
        return false;
      }

      // macOS: монтируем DMG - Finder открывает окно с vysh.app,
      // дальше пользователь переносит приложение в Applications.
      if (Platform.isMacOS && ext == '.dmg') {
        await MacOSDmgUpdate.mountDmg(file.path);
        return false;
      }

      // Неизвестная комбинация: не молчим, отдаём пользователю файл.
      await LocalFiles.openUrl(file.uri.toString());
      return false;
    } catch (error, stack) {
      if (Platform.isWindows) {
        await WindowsUpdateLog.write(
          'Update failed before handoff: $error\n$stack',
        );
      }
      // Ловим и пробрасываем; временную папку подчищаем, но на Android и
      // macOS копия файла уже у установщика/в монтированном образе.
      if (!Platform.isWindows && !Platform.isAndroid && !Platform.isMacOS) {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      }
      rethrow;
    }
  }

  @visibleForTesting
  static String extensionFromUrl(String url) {
    final path = Uri.parse(url).path.toLowerCase();
    for (final ext in [
      '.tar.gz',
      '.zip',
      '.dmg',
      '.deb',
      '.rpm',
      '.apk',
      '.ipa',
    ]) {
      if (path.endsWith(ext)) return ext;
    }
    throw UpdateInstallException(
      UpdateInstallError.unsupportedType,
      path.split('/').last,
    );
  }

  // ── Скачивание ──

  /// Разрешённые хосты для скачивания релизов и контрольных сумм.
  static bool isTrustedDownloadUrl(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || uri.scheme.toLowerCase() != 'https') return false;
    final host = uri.host.toLowerCase();
    if (host.isEmpty) return false;
    return host == 'github.com' ||
        host.endsWith('.github.com') ||
        host.endsWith('.githubusercontent.com');
  }

  /// Выполнить GET-запрос с ручной проверкой каждого редиректа (защита от
  /// HTTPS -> HTTP downgrade и редиректов на недоверенные домены).
  static Future<HttpClientResponse> _getTrusted(
    HttpClient client,
    String initialUrl, {
    int maxRedirects = 5,
  }) async {
    var current = initialUrl;
    for (var hop = 0; hop <= maxRedirects; hop++) {
      if (!isTrustedDownloadUrl(current)) {
        throw UpdateInstallException(
          UpdateInstallError.downloadFailed,
          'untrusted URL: $current',
        );
      }
      final uri = Uri.parse(current);
      final request = await client.getUrl(uri).timeout(
        const Duration(seconds: 15),
        onTimeout: () {
          client.close(force: true);
          throw const UpdateInstallException(
            UpdateInstallError.downloadFailed,
          );
        },
      );
      request.followRedirects = false;
      request.headers.set(HttpHeaders.userAgentHeader, 'vysh-updater');

      final response = await request.close().timeout(
        const Duration(seconds: 30),
        onTimeout: () {
          client.close(force: true);
          throw const UpdateInstallException(UpdateInstallError.downloadFailed);
        },
      );
      if (response.isRedirect &&
          response.headers.value(HttpHeaders.locationHeader) != null) {
        final loc = response.headers.value(HttpHeaders.locationHeader)!;
        unawaited(response.drain<void>().catchError((_) {}));
        current = uri.resolve(loc).toString();
        continue;
      }
      return response;
    }
    throw const UpdateInstallException(
      UpdateInstallError.downloadFailed,
      'too many redirects',
    );
  }

  static Future<void> _download(
    UpdateInfo info,
    File target,
    void Function(int, int)? onProgress,
  ) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final response = await _getTrusted(client, info.downloadUrl);
      if (response.statusCode != 200) {
        throw UpdateInstallException(
          UpdateInstallError.downloadFailed,
          'HTTP ${response.statusCode}',
        );
      }

      final sink = target.openWrite();
      var received = 0;
      final total = response.contentLength;
      try {
        // Таймаут простоя: оборванное соединение без FIN иначе вешало бы
        // скачивание (и окно обновления) навсегда.
        await for (final chunk in response.timeout(
          const Duration(seconds: 60),
        )) {
          sink.add(chunk);
          received += chunk.length;
          if (total > 0) onProgress?.call(received, total);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      // Недокачанный файл не применяем.
      if (total > 0 && received != total) {
        throw UpdateInstallException(
          UpdateInstallError.downloadFailed,
          '$received / $total',
        );
      }
    } on UpdateInstallException {
      rethrow;
    } on SocketException catch (e) {
      throw UpdateInstallException(UpdateInstallError.downloadFailed, '$e');
    } on HttpException catch (e) {
      throw UpdateInstallException(UpdateInstallError.downloadFailed, '$e');
    } on TimeoutException {
      throw const UpdateInstallException(
        UpdateInstallError.downloadFailed,
        'timeout',
      );
    } on FileSystemException catch (e) {
      throw UpdateInstallException(UpdateInstallError.writeFailed, '$e');
    } finally {
      client.close(force: true);
    }
  }

  // ── Проверка хеша ──

  /// Обязательная (fail-closed) проверка SHA-256: если манифест отсутствует,
  /// не скачался или не содержит нашего файла - установка отменяется.
  static Future<void> _verifyDownloadedFile(File file, UpdateInfo info) async {
    final checksumUrl = info.checksumUrl;
    if (checksumUrl == null || checksumUrl.isEmpty) {
      throw UpdateInstallException(
        UpdateInstallError.checksumMissing,
        info.assetName,
      );
    }

    final manifest = await _fetchManifest(checksumUrl);
    final expected = parseSha256(manifest, info.assetName);
    if (expected == null) {
      throw UpdateInstallException(
        UpdateInstallError.checksumMissing,
        info.assetName,
      );
    }

    final actual = await sha256OfFile(file);
    if (actual.toLowerCase() != expected) {
      throw UpdateInstallException(
        UpdateInstallError.checksumMismatch,
        info.assetName,
      );
    }
  }

  /// SHA-256 файла потоком, без чтения целиком в память.
  static Future<String> sha256OfFile(File file) async {
    final digest = SHA256Digest();
    await for (final chunk in file.openRead()) {
      final bytes = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
      digest.update(bytes, 0, bytes.length);
    }
    final full = Uint8List(digest.digestSize);
    digest.doFinal(full, 0);
    return full.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  static Future<String> _fetchManifest(String url) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final response = await _getTrusted(client, url);
      if (response.statusCode != 200) {
        throw UpdateInstallException(
          UpdateInstallError.downloadFailed,
          'SHA256SUMS: HTTP ${response.statusCode}',
        );
      }
      return await response
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 30));
    } on UpdateInstallException {
      rethrow;
    } catch (e) {
      throw UpdateInstallException(
        UpdateInstallError.downloadFailed,
        'SHA256SUMS: $e',
      );
    } finally {
      client.close(force: true);
    }
  }

  /// Хеш [assetName] из манифеста формата `sha256sum`
  /// (`<hex>  <имя>` или `<hex> *<имя>`). Имя сверяется целиком, без учёта
  /// регистра. Строка без имени (файл `<имя>.sha256` с одним хешем)
  /// принимается, только если в манифесте ровно один хеш. Хеш чужого файла
  /// не подставляется никогда.
  @visibleForTesting
  static String? parseSha256(String manifest, String assetName) {
    final linePattern = RegExp(r'^\s*([a-fA-F0-9]{64})(?:\s+\*?(.*?))?\s*$');
    final lowerAsset = assetName.toLowerCase();
    final entries = <({String hash, String name})>[];

    for (final line in const LineSplitter().convert(manifest)) {
      final m = linePattern.firstMatch(line);
      if (m == null) continue;
      final name = (m.group(2) ?? '').trim();
      // В манифесте бывает путь: dist/vysh-...zip - сравниваем имя файла.
      final base = name.split(RegExp(r'[/\\]')).last.toLowerCase();
      entries.add((hash: m.group(1)!.toLowerCase(), name: base));
    }

    if (lowerAsset.isNotEmpty) {
      for (final e in entries) {
        if (e.name == lowerAsset) return e.hash;
      }
    }
    if (entries.length == 1 && entries.single.name.isEmpty) {
      return entries.single.hash;
    }
    return null;
  }
}

/// Почему установка не удалась. Текст выбирает интерфейс (l10n).
enum UpdateInstallError {
  /// Неизвестный формат файла обновления.
  unsupportedType,

  /// Скачивание не началось / прервалось / сервер ответил ошибкой.
  downloadFailed,

  /// Не удалось записать файл на диск.
  writeFailed,

  /// Для файла не опубликован SHA-256, или хеш не совпал.
  checksumMissing,
  checksumMismatch,

  /// Архив без приложения или распаковка не удалась.
  badArchive,

  /// Платформа не поддерживает такой способ установки.
  wrongPlatform,

  /// Установщик отработал, но скопировать файлы не удалось.
  copyFailed,
}

/// Ошибка установки обновления; detail - исходная причина.
class UpdateInstallException implements Exception {
  const UpdateInstallException(this.error, [this.detail]);

  final UpdateInstallError error;
  final String? detail;

  @override
  String toString() => detail == null
      ? 'UpdateInstallException(${error.name})'
      : 'UpdateInstallException(${error.name}, $detail)';
}

// ── Windows: portable zip ──

/// Подмена файлов запущенного приложения PowerShell-скриптом: дождаться
/// выхода, скопировать файлы через robocopy с повторами и перезапустить.
class WindowsZipUpdate {
  WindowsZipUpdate._();

  static const exeName = 'vysh.exe';

  @visibleForTesting
  static String? findPayloadRoot(Directory extractDir) {
    final atRoot = File('${extractDir.path}${Platform.pathSeparator}$exeName');
    if (atRoot.existsSync()) return extractDir.path;

    final subdirs = extractDir
        .listSync()
        .whereType<Directory>()
        .where((d) => !d.uri.pathSegments.last.startsWith('.'))
        .toList();

    if (subdirs.length == 1) {
      final nested = File(
        '${subdirs.single.path}${Platform.pathSeparator}$exeName',
      );
      if (nested.existsSync()) return subdirs.single.path;
    }
    for (final dir in subdirs) {
      if (File('${dir.path}${Platform.pathSeparator}$exeName').existsSync()) {
        return dir.path;
      }
    }
    return null;
  }

  static Future<bool> applyPortableZipUpdate({
    required String zipPath,
    Future<void> Function()? beforeRestart,
  }) async {
    if (!Platform.isWindows) {
      throw const UpdateInstallException(
        UpdateInstallError.wrongPlatform,
        'Windows',
      );
    }

    final zipFile = File(zipPath);
    if (!await zipFile.exists()) {
      throw const UpdateInstallException(UpdateInstallError.badArchive);
    }

    final appDir = File(Platform.resolvedExecutable).parent.path;
    final exePath = Platform.resolvedExecutable;
    final staging = await zipFile.parent.createTemp('vysh_staging_');
    final extractDir = Directory('${staging.path}\\extracted');

    WindowsUpdateHandoff? handoff;
    try {
      await extractDir.create(recursive: true);
      await WindowsUpdateLog.write('Extracting $zipPath to ${extractDir.path}');
      await _extractZip(zipPath, extractDir.path);
      await WindowsUpdateLog.write('Extraction complete');

      final payloadRoot = findPayloadRoot(extractDir);
      if (payloadRoot == null) {
        throw const UpdateInstallException(
          UpdateInstallError.badArchive,
          'vysh.exe',
        );
      }

      handoff = await WindowsUpdateHandoff.start(
        staging: staging,
        sourceDir: payloadRoot,
        targetDir: appDir,
        exePath: exePath,
        appPid: pid,
        cleanupDir: zipFile.parent.path,
      );
      // Do not close the app until PowerShell has parsed, started, checked
      // permissions (including UAC), and confirmed that it can proceed.
      await handoff.waitUntilReady();
      await WindowsUpdateLog.write(
        'Installer ready; preparing to close application',
      );
      if (beforeRestart != null) {
        try {
          await beforeRestart().timeout(const Duration(seconds: 2));
        } catch (error) {
          await WindowsUpdateLog.write(
            'beforeRestart warning (continuing update): $error',
          );
        }
      }
      await WindowsUpdateLog.write(
        'Confirming update handoff; application will exit',
      );
      await handoff.proceed();
    } catch (_) {
      await handoff?.cancel();
      if (handoff == null) {
        try {
          await staging.delete(recursive: true);
        } catch (_) {}
      }
      rethrow;
    }

    _terminateCurrentProcess();
  }

  static Future<void> _extractZip(String zipPath, String destination) async {
    final result =
        await Process.run(WindowsUpdateHandoff.powershellExecutable, [
          '-NoProfile',
          '-ExecutionPolicy',
          'Bypass',
          '-Command',
          'Expand-Archive -LiteralPath '
              "'${_escapePs(zipPath)}' -DestinationPath "
              "'${_escapePs(destination)}' -Force",
        ]);
    if (result.exitCode != 0) {
      final message = (result.stderr as String).trim();
      throw UpdateInstallException(
        UpdateInstallError.badArchive,
        message.isEmpty ? null : message,
      );
    }
  }

  static String _escapePs(String value) => value.replaceAll("'", "''");

  @visibleForTesting
  static String updaterScript() => r'''
param(
  [Parameter(Mandatory = $true)][string]$SourceDir,
  [Parameter(Mandatory = $true)][string]$TargetDir,
  [Parameter(Mandatory = $true)][string]$ExePath,
  [Parameter(Mandatory = $true)][int]$AppPid,
  [Parameter(Mandatory = $true)][string]$CleanupDir,
  [Parameter(Mandatory = $true)][string]$StatusFile,
  [Parameter(Mandatory = $true)][string]$ProceedFile,
  [Parameter(Mandatory = $true)][string]$CancelFile,
  [Parameter(Mandatory = $true)][string]$LogFile,
  [int]$GracefulWaitMs = 5000,
  [int]$CopyRetries = 10,
  [switch]$NoErrorDialog,
  [switch]$Elevated
)

$ErrorActionPreference = 'Stop'
$log = $LogFile
$script:mutex = $null
$script:mutexHeld = $false
try { Set-Location -LiteralPath ([IO.Path]::GetTempPath()) } catch {}

function Quote([string]$s) { '"' + ($s -replace '(\\+)$', '$1$1') + '"' }

function Log($m) {
  try { "$(Get-Date -Format o)  $m" | Out-File -FilePath $log -Append -Encoding utf8 } catch {}
}
Log "=== update start: source=$SourceDir target=$TargetDir exe=$ExePath pid=$AppPid"

function ReleaseUpdateMutex() {
  if ($script:mutexHeld -and $null -ne $script:mutex) {
    try { $script:mutex.ReleaseMutex() } catch {}
    $script:mutexHeld = $false
  }
  if ($null -ne $script:mutex) {
    try { $script:mutex.Dispose() } catch {}
    $script:mutex = $null
  }
}

function Status([string]$state, [string]$detail = '') {
  $tmp = $StatusFile + '.tmp'
  @{state=$state; detail=$detail} | ConvertTo-Json -Compress |
    Set-Content -LiteralPath $tmp -Encoding UTF8
  Move-Item -LiteralPath $tmp -Destination $StatusFile -Force
}

function Fail([string]$message) {
  Log $message
  ReleaseUpdateMutex
  try { Status 'failed' $message } catch {}
  if (-not $NoErrorDialog -and (Test-Path -LiteralPath $ProceedFile)) {
    try {
      Add-Type -AssemblyName System.Windows.Forms
      [void][System.Windows.Forms.MessageBox]::Show(
        "vysh update failed. Downloaded files were kept in: $CleanupDir`nLog: $log`n$message", 'vysh update')
    } catch {}
  }
  exit 1
}

# Get-FileHash is an optional module command on some Windows PowerShell hosts.
function Hash([string]$path) {
  $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
  $stream = New-Object System.IO.FileStream($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
  $sha = [Security.Cryptography.SHA256]::Create()
  try { return [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '') }
  finally { $stream.Dispose(); $sha.Dispose() }
}

function HashText([string]$text) {
  $bytes = [Text.Encoding]::UTF8.GetBytes($text)
  $sha = [Security.Cryptography.SHA256]::Create()
  try { return [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '') }
  finally { $sha.Dispose() }
}

# Resolve DOS 8.3 short segments (e.g. RUNNER~1) into canonical long directory names.
function CanonicalDir([string]$p) {
  try {
    $cur = New-Object System.IO.DirectoryInfo([IO.Path]::GetFullPath($p))
    if (-not $cur.Exists) { return $cur.FullName.TrimEnd('\') }
    $parts = New-Object System.Collections.Generic.List[string]
    while ($null -ne $cur.Parent) {
      $exact = $cur.Parent.GetDirectories($cur.Name)
      if ($exact.Length -gt 0) {
        $parts.Add($exact[0].Name)
      } else {
        $parts.Add($cur.Name)
      }
      $cur = $cur.Parent
    }
    $parts.Reverse()
    $root = $cur.FullName.TrimEnd('\')
    if ($parts.Count -eq 0) { return $root }
    return ($root + '\' + [string]::Join('\', $parts))
  } catch {
    return [IO.Path]::GetFullPath($p).TrimEnd('\')
  }
}

try {
if (-not (Test-Path -LiteralPath (Join-Path $SourceDir 'vysh.exe') -PathType Leaf)) {
  throw 'Update archive does not contain vysh.exe'
}
if (Test-Path -LiteralPath $CancelFile) { exit 1 }

# 2) если в папку установки нельзя писать (Program Files) - перезапуск
#    скрипта с повышением прав.
$writable = $false
try {
  $probe = Join-Path $TargetDir ('.upd_' + [System.Guid]::NewGuid().ToString('N'))
  [System.IO.File]::WriteAllText($probe, 'x')
  Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
  $writable = $true
} catch { $writable = $false }

$isAdmin = ([Security.Principal.WindowsPrincipal] `
  [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $writable -and -not $isAdmin) {
  Log "target not writable; relaunching elevated"
  Status 'elevating'
  # PowerShell 5.1 склеивает массив -ArgumentList через пробел без кавычек:
  # путь "C:\Program Files\vysh" развалился бы на части. Собираем строку
  # сами; хвостовые \ удваиваются, чтобы не экранировать закрывающую кавычку.
  $argLine = @(
    '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
    '-File', (Quote $PSCommandPath),
    '-SourceDir', (Quote $SourceDir),
    '-TargetDir', (Quote $TargetDir),
    '-ExePath', (Quote $ExePath),
    '-AppPid', $AppPid,
    '-CleanupDir', (Quote $CleanupDir),
    '-StatusFile', (Quote $StatusFile),
    '-ProceedFile', (Quote $ProceedFile),
    '-CancelFile', (Quote $CancelFile),
    '-LogFile', (Quote $LogFile),
    '-GracefulWaitMs', $GracefulWaitMs,
    '-CopyRetries', $CopyRetries,
    '-Elevated'
  ) -join ' '
  if ($NoErrorDialog) { $argLine += ' -NoErrorDialog' }
  try {
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $psExe)) { $psExe = 'powershell.exe' }
    Start-Process -FilePath $psExe -Verb RunAs -WorkingDirectory ([IO.Path]::GetTempPath()) -ArgumentList $argLine
    exit 0
  } catch {
    Fail "elevation failed: $_"
  }
}

if (-not $writable) { throw "Target directory is not writable: $TargetDir" }
if (Test-Path -LiteralPath $CancelFile) { exit 1 }
Status 'ready'
Log 'ready; waiting for application handoff'

# The main app can still cancel (for example, saving settings failed).
$deadline = (Get-Date).AddSeconds(120)
while (-not (Test-Path -LiteralPath $ProceedFile)) {
  if (Test-Path -LiteralPath $CancelFile) { Log 'handoff cancelled'; exit 1 }
  if ((Get-Date) -gt $deadline) { throw 'Application did not confirm update handoff' }
  Start-Sleep -Milliseconds 100
}

$targetCanonical = CanonicalDir $TargetDir
$mutexId = 'Local\VyshUpdate_' + (HashText $targetCanonical.ToLowerInvariant()).Substring(0, 24)
$script:mutex = New-Object System.Threading.Mutex($false, $mutexId)
try {
  $script:mutexHeld = $script:mutex.WaitOne(120000)
} catch [System.Threading.AbandonedMutexException] {
  $script:mutexHeld = $true
}
if (-not $script:mutexHeld) {
  throw 'Another vysh update is already in progress for this directory'
}

# Wait gracefully for the old process to exit; if it hangs during teardown after
# already confirming handoff via $ProceedFile, force-terminate it.
$graceDeadline = (Get-Date).AddMilliseconds($GracefulWaitMs)
while (Get-Process -Id $AppPid -ErrorAction SilentlyContinue) {
  if (Test-Path -LiteralPath $CancelFile) { exit 1 }
  if ((Get-Date) -ge $graceDeadline) { break }
  Start-Sleep -Milliseconds 100
}
if (Get-Process -Id $AppPid -ErrorAction SilentlyContinue) {
  Log "process $AppPid still running after ${GracefulWaitMs}ms; forcing termination"
  try { Stop-Process -Id $AppPid -Force -ErrorAction SilentlyContinue } catch {}
  $killDeadline = (Get-Date).AddSeconds(15)
  while (Get-Process -Id $AppPid -ErrorAction SilentlyContinue) {
    if (Test-Path -LiteralPath $CancelFile) { exit 1 }
    if ((Get-Date) -gt $killDeadline) {
      throw "Application (pid=$AppPid) is still running; update cancelled"
    }
    Start-Sleep -Milliseconds 100
  }
}

$exeLeaf = [IO.Path]::GetFileNameWithoutExtension($ExePath)
function GetTargetProcesses() {
  $found = New-Object System.Collections.Generic.List[System.Diagnostics.Process]
  foreach ($proc in @(Get-Process -Name $exeLeaf -ErrorAction SilentlyContinue)) {
    if ($null -eq $proc -or $proc.Id -eq $PID) { continue }
    $pPath = $null
    try { $pPath = $proc.MainModule.FileName } catch {}
    if (-not $pPath) { try { $pPath = $proc.Path } catch {} }
    if ($pPath) {
      $pDir = CanonicalDir ([IO.Path]::GetDirectoryName($pPath))
      if ($pDir.Equals($targetCanonical, [StringComparison]::OrdinalIgnoreCase) -or
          $pDir.StartsWith($targetCanonical + '\', [StringComparison]::OrdinalIgnoreCase)) {
        $found.Add($proc)
      }
    }
  }
  return $found.ToArray()
}

$siblingWait = (Get-Date).AddMilliseconds(1500)
while (@(GetTargetProcesses).Count -gt 0 -and (Get-Date) -lt $siblingWait) {
  Start-Sleep -Milliseconds 150
}
foreach ($sib in @(GetTargetProcesses)) {
  Log "stopping sibling $exeLeaf process pid=$($sib.Id)"
  try { Stop-Process -Id $sib.Id -Force -ErrorAction SilentlyContinue } catch {}
}
$siblingKillDeadline = (Get-Date).AddSeconds(10)
while (@(GetTargetProcesses).Count -gt 0) {
  if ((Get-Date) -gt $siblingKillDeadline) {
    throw "Another $exeLeaf instance in $TargetDir is still running; update cancelled"
  }
  Start-Sleep -Milliseconds 150
}

Start-Sleep -Milliseconds 300
if (Test-Path -LiteralPath $CancelFile) { exit 1 }

# Match by child names instead of substring offsets: PowerShell/.NET may
# expand a DOS 8.3 path (RUNNER~1) into a longer path during enumeration.
function VerifyDirectory([string]$source, [string]$destination) {
  foreach ($file in [IO.Directory]::EnumerateFiles($source)) {
    $installed = [IO.Path]::Combine($destination, [IO.Path]::GetFileName($file))
    if (-not [IO.File]::Exists($installed) -or (Hash $file) -ne (Hash $installed)) {
      throw "Installed file does not match update: $installed"
    }
  }
  foreach ($dir in [IO.Directory]::EnumerateDirectories($source)) {
    VerifyDirectory $dir ([IO.Path]::Combine($destination, [IO.Path]::GetFileName($dir)))
  }
}

function ClearReadOnly([string]$path) {
  if ([IO.File]::Exists($path)) {
    try {
      $attr = [IO.File]::GetAttributes($path)
      if (($attr -band [IO.FileAttributes]::ReadOnly) -ne 0) {
        [IO.File]::SetAttributes($path, ($attr -band (-bnot [IO.FileAttributes]::ReadOnly)))
      }
    } catch {}
  }
}

$relFiles = New-Object System.Collections.Generic.List[string]
function CollectFiles([string]$dir, [string]$prefix) {
  foreach ($f in [IO.Directory]::EnumerateFiles($dir)) {
    $name = [IO.Path]::GetFileName($f)
    if ($prefix.Length -eq 0) { $relFiles.Add($name) } else { $relFiles.Add("$prefix\$name") }
  }
  foreach ($d in [IO.Directory]::EnumerateDirectories($dir)) {
    $name = [IO.Path]::GetFileName($d)
    $next = $(if ($prefix.Length -eq 0) { $name } else { "$prefix\$name" })
    CollectFiles $d $next
  }
}
CollectFiles $SourceDir ''

# Copy .exe, .dll, and mapped font files first so any OS image/section lock fails
# before touching data\app.so, and back up every existing file for full rollback.
$p0 = New-Object System.Collections.Generic.List[string]
$p1 = New-Object System.Collections.Generic.List[string]
$p2 = New-Object System.Collections.Generic.List[string]
$p3 = New-Object System.Collections.Generic.List[string]
foreach ($rel in $relFiles) {
  $ext = [IO.Path]::GetExtension($rel).ToLowerInvariant()
  if ($ext -eq '.exe') { $p0.Add($rel) }
  elseif ($ext -eq '.dll') { $p1.Add($rel) }
  elseif ($ext -eq '.ttf' -or $ext -eq '.otf') { $p2.Add($rel) }
  else { $p3.Add($rel) }
}
$p0.Sort([StringComparer]::OrdinalIgnoreCase)
$p1.Sort([StringComparer]::OrdinalIgnoreCase)
$p2.Sort([StringComparer]::OrdinalIgnoreCase)
$p3.Sort([StringComparer]::OrdinalIgnoreCase)
$orderedFiles = New-Object System.Collections.Generic.List[string]
$orderedFiles.AddRange($p0)
$orderedFiles.AddRange($p1)
$orderedFiles.AddRange($p2)
$orderedFiles.AddRange($p3)

$backupDir = Join-Path $CleanupDir ('backup_' + [System.Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($backupDir)
$backedUpSet = New-Object System.Collections.Generic.HashSet[string]([StringComparer]::OrdinalIgnoreCase)
foreach ($rel in $orderedFiles) {
  $dst = Join-Path $TargetDir $rel
  if ([IO.File]::Exists($dst)) {
    $bak = Join-Path $backupDir $rel
    $bakParent = [IO.Path]::GetDirectoryName($bak)
    if (-not [IO.Directory]::Exists($bakParent)) {
      [void][IO.Directory]::CreateDirectory($bakParent)
    }
    $copiedBackup = $false
    for ($bTry = 1; $bTry -le 5; $bTry++) {
      try {
        [IO.File]::Copy($dst, $bak, $true)
        $copiedBackup = $true
        break
      } catch {
        if ($bTry -eq 5) { throw "Cannot back up existing file ${rel}: $($_.Exception.Message)" }
        Start-Sleep -Milliseconds 300
      }
    }
    if ($copiedBackup) { [void]$backedUpSet.Add($rel) }
  }
}
Log "backed up $($backedUpSet.Count) existing files (total payload: $($orderedFiles.Count))"

$createdFiles = New-Object System.Collections.Generic.HashSet[string]([StringComparer]::OrdinalIgnoreCase)
$overwrittenFiles = New-Object System.Collections.Generic.HashSet[string]([StringComparer]::OrdinalIgnoreCase)

function RollbackTarget() {
  Log 'rolling back target directory from backup'
  $rollbackErrors = 0
  foreach ($rel in $createdFiles) {
    $dst = Join-Path $TargetDir $rel
    if ([IO.File]::Exists($dst)) {
      try {
        ClearReadOnly $dst
        [IO.File]::Delete($dst)
      } catch {
        $rollbackErrors++
        Log "rollback delete failed for ${rel}: $($_.Exception.Message)"
      }
    }
  }
  foreach ($rel in $overwrittenFiles) {
    $bak = Join-Path $backupDir $rel
    $dst = Join-Path $TargetDir $rel
    if ([IO.File]::Exists($bak)) {
      try {
        if ([IO.File]::Exists($dst) -and (Hash $dst) -eq (Hash $bak)) { continue }
        $dstParent = [IO.Path]::GetDirectoryName($dst)
        if (-not [IO.Directory]::Exists($dstParent)) {
          [void][IO.Directory]::CreateDirectory($dstParent)
        }
        ClearReadOnly $dst
        [IO.File]::Copy($bak, $dst, $true)
      } catch {
        $rollbackErrors++
        Log "rollback restore failed for ${rel}: $($_.Exception.Message)"
      }
    }
  }
  Log "rollback finished (errors=$rollbackErrors)"
  if ($rollbackErrors -eq 0) {
    Remove-Item -LiteralPath $backupDir -Recurse -Force -ErrorAction SilentlyContinue
  }
}

$installedOk = $false
$lastCopyError = ''
try {
  for ($attempt = 1; $attempt -le $CopyRetries; $attempt++) {
    $failedRel = $null
    foreach ($rel in $orderedFiles) {
      $src = Join-Path $SourceDir $rel
      $dst = Join-Path $TargetDir $rel
      $dstParent = [IO.Path]::GetDirectoryName($dst)
      try {
        if (-not [IO.Directory]::Exists($dstParent)) {
          [void][IO.Directory]::CreateDirectory($dstParent)
        }
        ClearReadOnly $dst
        if ($backedUpSet.Contains($rel)) {
          [void]$overwrittenFiles.Add($rel)
        } else {
          [void]$createdFiles.Add($rel)
        }
        [IO.File]::Copy($src, $dst, $true)
      } catch {
        $failedRel = $rel
        $lastCopyError = "${rel}: $($_.Exception.Message)"
        Log "copy attempt $attempt/$CopyRetries failed on $lastCopyError"
        break
      }
    }
    if ($null -eq $failedRel) {
      VerifyDirectory $SourceDir $TargetDir
      $installedOk = $true
      break
    }
    foreach ($sib in @(GetTargetProcesses)) {
      Log "stopping interfering $exeLeaf process pid=$($sib.Id) during retry"
      try { Stop-Process -Id $sib.Id -Force -ErrorAction SilentlyContinue } catch {}
    }
    if ($attempt -lt $CopyRetries) {
      Start-Sleep -Milliseconds 600
    }
  }
  if (-not $installedOk) {
    throw "Update copy failed after $CopyRetries attempts ($lastCopyError)"
  }
} catch {
  RollbackTarget
  throw
}

Remove-Item -LiteralPath $backupDir -Recurse -Force -ErrorAction SilentlyContinue
Log 'all installed files verified'
$hasShell = $null -ne (Get-Process -Name explorer -ErrorAction SilentlyContinue)
if ($Elevated -and $hasShell) {
  $explorer = Join-Path $env:SystemRoot 'explorer.exe'
  Start-Process -FilePath $explorer -ArgumentList (Quote $ExePath)
  Log "relaunched $ExePath via explorer (de-elevated)"
  Status 'complete' '0'
} else {
  $child = Start-Process -FilePath $ExePath -WorkingDirectory $TargetDir -PassThru
  Start-Sleep -Milliseconds 500
  $child.Refresh()
  if ($child.HasExited) { throw "New application exited immediately with code $($child.ExitCode)" }
  Log "relaunched $ExePath pid=$($child.Id)"
  Status 'complete' "$($child.Id)"
}
ReleaseUpdateMutex
Start-Sleep -Seconds 2
# Only remove the verified download and script after successful installation.
Remove-Item -LiteralPath $CleanupDir -Recurse -Force -ErrorAction SilentlyContinue
} catch {
  Fail "update failed: $_"
} finally {
  ReleaseUpdateMutex
}
''';
}

typedef _GetCurrentProcessNative = IntPtr Function();
typedef _GetCurrentProcessDart = int Function();
typedef _TerminateProcessNative =
    Int32 Function(IntPtr hProcess, Uint32 uExitCode);
typedef _TerminateProcessDart = int Function(int hProcess, int uExitCode);

/// Immediately terminates the current process at the OS kernel level on Windows
/// (`TerminateProcess(GetCurrentProcess(), 0)`), avoiding Win32 `ExitProcess` /
/// `DllMain(DLL_PROCESS_DETACH)` loader-lock deadlocks in native plugins.
Never _terminateCurrentProcess() {
  if (Platform.isWindows) {
    try {
      final kernel32 = DynamicLibrary.open('kernel32.dll');
      final getCurrentProcess = kernel32
          .lookupFunction<_GetCurrentProcessNative, _GetCurrentProcessDart>(
            'GetCurrentProcess',
          );
      final terminateProcess = kernel32
          .lookupFunction<_TerminateProcessNative, _TerminateProcessDart>(
            'TerminateProcess',
          );
      terminateProcess(getCurrentProcess(), 0);
    } catch (_) {
      // Fall through to standard exit(0) if FFI lookup fails.
    }
  }
  exit(0);
}

/// Written by Dart before PowerShell starts, so startup failures leave diagnostics too.
class WindowsUpdateLog {
  WindowsUpdateLog._();
  static File get file => File(
    '${Directory.systemTemp.path}${Platform.pathSeparator}vysh_update.log',
  );
  static Future<void> write(String message) async {
    try {
      await file.writeAsString(
        '${DateTime.now().toIso8601String()} [app] $message\n',
        mode: FileMode.append,
        flush: true,
      );
    } catch (_) {
      /* Diagnostics must not hide the original installer error. */
    }
  }
}

/// Two-phase handoff: a launched process alone is not evidence of a ready installer.
class WindowsUpdateHandoff {
  WindowsUpdateHandoff(this.statusFile, this.proceedFile, this.cancelFile);
  final File statusFile;
  final File proceedFile;
  final File cancelFile;
  int? _exitCode;

  static String get powershellExecutable {
    final root = Platform.environment['SystemRoot'] ?? r'C:\Windows';
    return '$root\\System32\\WindowsPowerShell\\v1.0\\powershell.exe';
  }

  static Future<WindowsUpdateHandoff> start({
    required Directory staging,
    required String sourceDir,
    required String targetDir,
    required String exePath,
    required int appPid,
    required String cleanupDir,
    int? gracefulWaitMs,
    int? copyRetries,
    bool noErrorDialog = false,
  }) async {
    final sep = Platform.pathSeparator;
    final handoff = WindowsUpdateHandoff(
      File('${staging.path}${sep}status.json'),
      File('${staging.path}${sep}proceed'),
      File('${staging.path}${sep}cancel'),
    );
    final script = File('${staging.path}${sep}apply_update.ps1');
    await script.writeAsString(
      '\u{FEFF}${WindowsZipUpdate.updaterScript()}',
      flush: true,
    );
    final validation = await Process.run(
      powershellExecutable,
      [
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy',
        'Bypass',
        '-Command',
        r'$tokens = $null; $errors = $null; [void][System.Management.Automation.Language.Parser]::ParseFile($env:VYSH_UPDATE_SCRIPT, [ref]$tokens, [ref]$errors); if ($errors.Count -gt 0) { $errors | Out-String | Write-Error; exit 1 }',
      ],
      workingDirectory: Directory.systemTemp.path,
      environment: {'VYSH_UPDATE_SCRIPT': script.path},
    );
    if (validation.exitCode != 0) {
      await WindowsUpdateLog.write(
        'PowerShell validation failed: ${validation.stdout} ${validation.stderr}',
      );
      throw UpdateInstallException(
        UpdateInstallError.copyFailed,
        '${validation.stderr}',
      );
    }
    await WindowsUpdateLog.write('PowerShell script syntax verified');
    await WindowsUpdateLog.write(
      'Starting PowerShell helper: $powershellExecutable; script=${script.path}; source=$sourceDir; target=$targetDir',
    );
    String quote(String value) => "'${value.replaceAll("'", "''")}'";
    final invocation = [
      '&',
      quote(script.path.replaceAll('/', r'\')),
      '-SourceDir',
      quote(sourceDir.replaceAll('/', r'\')),
      '-TargetDir',
      quote(targetDir.replaceAll('/', r'\')),
      '-ExePath',
      quote(exePath.replaceAll('/', r'\')),
      '-AppPid',
      '$appPid',
      '-CleanupDir',
      quote(cleanupDir.replaceAll('/', r'\')),
      '-StatusFile',
      quote(handoff.statusFile.path.replaceAll('/', r'\')),
      '-ProceedFile',
      quote(handoff.proceedFile.path.replaceAll('/', r'\')),
      '-CancelFile',
      quote(handoff.cancelFile.path.replaceAll('/', r'\')),
      '-LogFile',
      quote(WindowsUpdateLog.file.path),
      if (gracefulWaitMs != null) ...['-GracefulWaitMs', '$gracefulWaitMs'],
      if (copyRetries != null) ...['-CopyRetries', '$copyRetries'],
      if (noErrorDialog) '-NoErrorDialog',
    ].join(' ');
    // One UTF-16LE argument avoids the additional Windows/PowerShell -File
    // command-line parsing layer, including spaces, apostrophes and Cyrillic.
    final encoded = base64Encode([
      for (final unit in invocation.codeUnits) ...[unit & 255, unit >> 8],
    ]);
    final process = await Process.start(
      powershellExecutable,
      [
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy',
        'Bypass',
        '-EncodedCommand',
        encoded,
      ],
      workingDirectory: Directory.systemTemp.path,
      mode: ProcessStartMode.normal,
    );
    // On Windows normal mode uses CREATE_NO_WINDOW and does not terminate
    // children when the parent exits. DETACHED_PROCESS prevents Windows
    // PowerShell from starting reliably; keep the startup streams instead.
    unawaited(
      process.exitCode.then((code) async {
        handoff._exitCode = code;
        await WindowsUpdateLog.write('PowerShell helper exited: code=$code');
      }),
    );
    await process.stdin.close();
    for (final output in [process.stdout, process.stderr]) {
      output.transform(systemEncoding.decoder).listen(
        (text) {
          final trimmed = text.trim();
          if (trimmed.isEmpty || trimmed == '#< CLIXML') return;
          unawaited(WindowsUpdateLog.write('PowerShell output: $trimmed'));
        },
        onError: (Object error) => unawaited(
          WindowsUpdateLog.write('PowerShell output error: $error'),
        ),
      );
    }
    await WindowsUpdateLog.write(
      'PowerShell helper spawned: pid=${process.pid}; awaiting readiness',
    );
    return handoff;
  }

  Future<void> waitUntilReady({
    Duration timeout = const Duration(seconds: 120),
  }) async {
    final timer = Stopwatch()..start();
    while (timer.elapsed < timeout) {
      if (await statusFile.exists()) {
        final raw = (await statusFile.readAsString()).replaceFirst(
          '\u{FEFF}',
          '',
        );
        final status = jsonDecode(raw) as Map<String, dynamic>;
        if (status['state'] == 'ready') return;
        if (status['state'] == 'elevating') {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          continue;
        }
        throw UpdateInstallException(
          UpdateInstallError.copyFailed,
          '${status['detail']}',
        );
      }
      if (_exitCode != null) {
        throw UpdateInstallException(
          UpdateInstallError.copyFailed,
          'PowerShell exited before readiness (code $_exitCode). See %TEMP%\\vysh_update.log',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    throw const UpdateInstallException(
      UpdateInstallError.copyFailed,
      'Windows updater did not start. See %TEMP%\\vysh_update.log',
    );
  }

  Future<void> proceed() async {
    await proceedFile.writeAsString('proceed', flush: true);
  }

  Future<void> cancel() async {
    try {
      await cancelFile.writeAsString('cancel', flush: true);
    } catch (_) {}
  }
}

// ── Linux: portable tar.gz ──

/// Обновление портативной сборки: распаковать tar.gz и скопировать поверх
/// через sh-скрипт после выхода (в запущенный файл Linux писать не даёт,
/// `--remove-destination` обходит это удалением + копированием).
class LinuxTarUpdate {
  LinuxTarUpdate._();

  static const exeName = 'vysh';

  @visibleForTesting
  static String? findPayloadRoot(Directory extractDir) {
    final atRoot = File('${extractDir.path}/$exeName');
    if (atRoot.existsSync()) return extractDir.path;
    for (final dir in extractDir.listSync().whereType<Directory>()) {
      if (File('${dir.path}/$exeName').existsSync()) return dir.path;
    }
    return null;
  }

  static Future<bool> applyPortable({
    required String archive,
    Future<void> Function()? beforeRestart,
  }) async {
    if (!Platform.isLinux) {
      throw const UpdateInstallException(
        UpdateInstallError.wrongPlatform,
        'Linux',
      );
    }

    final appDir = File(Platform.resolvedExecutable).parent.path;
    // Скрипт копирует уже после выхода приложения: если в папку программы
    // писать нельзя (/opt, /usr, AppImage), cp упадёт, и запустится старая
    // версия без единого сообщения. Проверяем заранее, пока можно показать
    // ошибку.
    if (!await _isWritable(appDir)) {
      throw UpdateInstallException(UpdateInstallError.copyFailed, appDir);
    }
    final staging = await Directory.systemTemp.createTemp('vysh-update-');
    try {
      final result = await Process.run('tar', [
        '-xzf',
        archive,
        '-C',
        staging.path,
      ]);
      if (result.exitCode != 0) {
        throw UpdateInstallException(
          UpdateInstallError.badArchive,
          _tail(result.stderr),
        );
      }

      final payload = findPayloadRoot(staging);
      if (payload == null) {
        throw const UpdateInstallException(
          UpdateInstallError.badArchive,
          'vysh',
        );
      }

      await _launchAfterExit(_portableScript, [
        payload,
        appDir,
        staging.path,
        archive,
      ]);
    } catch (_) {
      try {
        await staging.delete(recursive: true);
      } catch (_) {}
      rethrow;
    }

    if (beforeRestart != null) {
      try {
        await beforeRestart().timeout(const Duration(seconds: 2));
      } catch (_) {}
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
    exit(0);
  }

  static Future<bool> _isWritable(String dir) async {
    try {
      final probe = File('$dir/.vysh_update_probe_$pid');
      await probe.writeAsString('x', flush: true);
      await probe.delete();
      return true;
    } catch (_) {
      return false;
    }
  }

  static String? _tail(Object? stderr) {
    final lines = '$stderr'
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();
    if (lines.isEmpty) return null;
    return lines.skip(lines.length > 3 ? lines.length - 3 : 0).join('\n');
  }

  // ARCHIVE лежит в своей временной папке vysh-update-* - удаляем её
  // целиком, вместе со скриптом.
  static const _portableScript = r'''
SRC="$1"; DST="$2"; STAGING="$3"; ARCHIVE="$4"
log "=== portable update: $SRC -> $DST"
if cp -a --remove-destination "$SRC/." "$DST/" 2>>"$LOG"; then
  log "copied"
else
  log "copy FAILED"
fi
rm -rf "$STAGING" "$(dirname "$ARCHIVE")" 2>/dev/null
rm -f "$0" 2>/dev/null
setsid "$DST/vysh" >/dev/null 2>&1 < /dev/null &
''';

  /// setsid уводит процесс из нашей группы, чтобы exit(0) его не прихватил.
  static Future<void> _launchAfterExit(String body, List<String> args) async {
    final scriptDir = await Directory.systemTemp.createTemp('vysh-upd-');
    try {
      await Process.run('chmod', ['700', scriptDir.path]);
    } catch (_) {}
    final script = File('${scriptDir.path}/apply.sh');
    final logFile = '${scriptDir.path}/update.log';
    await script.writeAsString('$_waitForApp\n$body');
    final shArgs = [script.path, '$pid', logFile, ...args];
    try {
      await Process.start('setsid', [
        'sh',
        ...shArgs,
      ], mode: ProcessStartMode.detached);
    } on ProcessException {
      await Process.start('sh', shArgs, mode: ProcessStartMode.detached);
    }
  }

  static const _waitForApp = r'''
APPPID="$1"; LOG="$2"; shift 2
log() { printf '%s  %s\n' "$(date -Is 2>/dev/null)" "$1" >>"$LOG" 2>/dev/null; }
i=0
while [ "$i" -lt 120 ]; do
  kill -0 "$APPPID" 2>/dev/null || break
  sleep 1
  i=$((i+1))
done
sleep 1
''';
}

// ── macOS: DMG ──

/// Обновление на macOS: смонтировать скачанный DMG через `hdiutil attach` -
/// Finder открывает окно с vysh.app и ссылкой на /Applications, дальше
/// пользователь переносит приложение (стандартный UX установки на macOS).
/// Приложение продолжает работать: подмена запущенного .app на macOS
/// возможна, но требует отключения Gatekeeper-проверок и права на запись
/// в /Applications - система надёжнее.
class MacOSDmgUpdate {
  MacOSDmgUpdate._();

  static Future<void> mountDmg(String dmgPath) async {
    final result = await Process.run('hdiutil', [
      'attach',
      '-noautoopen',
      dmgPath,
    ]);
    if (result.exitCode != 0) {
      final message = (result.stderr as String).trim();
      throw UpdateInstallException(
        UpdateInstallError.badArchive,
        message.isEmpty ? null : message,
      );
    }
    // В Finder окно образа открывает сам hdiutil при монтировании без
    // -noautoopen; с ним открываем вручную, чтобы пользователь увидел
    // vysh.app сразу.
    final mountPoint = mountPointOf(result.stdout as String);
    if (mountPoint != null) {
      await Process.start('open', [
        mountPoint,
      ], mode: ProcessStartMode.detached);
    }
  }

  /// stdout hdiutil: таблица смонтированных разделов, точка монтирования -
  /// последняя колонка (колонки разделены табуляцией) строки вида:
  /// `/dev/disk4s1  Apple_HFS  /Volumes/vysh`. В имени тома бывают
  /// пробелы (`/Volumes/vysh 0.5`), поэтому берём всё от `/Volumes/` до
  /// конца строки, а не последнее «слово».
  @visibleForTesting
  static String? mountPointOf(String stdout) {
    final lines = stdout
        .split('\n')
        .map((l) => l.trimRight())
        .where((l) => l.isNotEmpty)
        .toList();
    for (final line in lines.reversed) {
      final at = line.indexOf('/Volumes/');
      if (at >= 0) return line.substring(at);
    }
    return null;
  }
}
