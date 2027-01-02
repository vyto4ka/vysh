import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Где vysh хранит свои файлы (хосты, настройки, known_hosts).
///
/// Всегда в профиле пользователя - неважно, откуда запущен exe.
/// Поэтому обновление = удалить старую папку с программой и распаковать
/// новую: хосты и настройки останутся.
///
/// * Android: getApplicationDocumentsDirectory() / vysh
/// * Windows: `%APPDATA%\vysh`
/// * Linux: `$XDG_CONFIG_HOME/vysh` (обычно `~/.config/vysh`)
/// * macOS: `~/Library/Application Support/vysh`
/// * переменная `VYSH_CONFIG_DIR` (ПК) задаёт свою папку
class AppPaths {
  AppPaths._();

  static Directory? _configDir;
  static Directory? _documentsDir;
  static Directory? _fallbackDir;

  static Directory get configDir {
    if (kIsWeb) return Directory('/vysh');
    try {
      return _configDir ??
          (_fallbackDir ??= Directory.systemTemp.createTempSync('vysh-'));
    } catch (_) {
      return Directory('/vysh');
    }
  }

  /// Пользовательская папка Documents на iOS (видна в приложении «Файлы»).
  /// На остальных платформах null.
  static Directory? get iosDocumentsDir => _documentsDir;

  /// Папку профиля создать не удалось: данные временно пишутся во
  /// временную папку, и пользователь должен об этом узнать.
  static ({String path, String error})? initError;

  static Future<void> init() async {
    if (kIsWeb) return;
    String? path;
    try {
      path = await _resolve();
      final dir = Directory(path);
      await dir.create(recursive: true);
      if (Platform.isLinux || Platform.isMacOS) {
        try {
          await Process.run('chmod', ['700', dir.path]);
        } catch (_) {}
      }
      _configDir = dir;
      if (Platform.isIOS) {
        try {
          final docs = await getApplicationDocumentsDirectory();
          await docs.create(recursive: true);
          _documentsDir = docs;
        } catch (_) {}
      }
    } catch (e) {
      initError = (path: path ?? '?', error: '$e');
    }
  }

  static File file(String name) => File(_join(configDir.path, name));

  /// Держит блокировку профиля, пока процесс жив (ОС снимет её сама).
  // ignore: unused_field - ссылка держит файл открытым, а с ним и блокировку.
  static RandomAccessFile? _lock;

  /// false - профиль уже занят другим запущенным vysh: два экземпляра
  /// перезаписывали бы друг другу hosts.json и known_hosts.json.
  static Future<bool> lockProfile() async {
    if (kIsWeb || Platform.isAndroid || Platform.isIOS) return true;
    try {
      final f = await file('vysh.lock').open(mode: FileMode.append);
      try {
        await f.lock(FileLock.exclusive);
      } on FileSystemException {
        await f.close();
        return false;
      }
      _lock = f;
    } catch (_) {
      // Файл блокировки не создать - не мешаем запуску.
    }
    return true;
  }

  /// Своя папка профиля для тестов.
  @visibleForTesting
  static set configDirForTest(Directory dir) => _configDir = dir;

  /// Своя папка Documents для тестов.
  @visibleForTesting
  static set iosDocumentsDirForTest(Directory? dir) => _documentsDir = dir;

  static Future<String> _resolve() async {
    if (kIsWeb) return 'vysh';
    try {
      if (Platform.isIOS) {
        // Профиль (hosts.json, settings.json, keys/) держим в Application Support,
        // а не в Documents: Documents открыта в приложении «Файлы» (UIFileSharingEnabled)
        // для скачанных по SFTP файлов и не должна светить конфиги и приватные ключи.
        final support = await getApplicationSupportDirectory();
        return _join(support.path, 'vysh');
      }
      if (Platform.isAndroid) {
        final docs = await getApplicationDocumentsDirectory();
        return _join(docs.path, 'vysh');
      }
      final env = Platform.environment;
      // Отдельный профиль: демо-стенд для скриншотов, тесты (tools/demo).
      final custom = env['VYSH_CONFIG_DIR'];
      if (custom != null && custom.trim().isNotEmpty) return custom.trim();
      if (Platform.isWindows) {
        final base = env['APPDATA'] ?? env['USERPROFILE'] ?? '.';
        return _join(base, 'vysh');
      }
      if (Platform.isMacOS) {
        final base = _join(env['HOME'] ?? '.', 'Library/Application Support');
        return _join(base, 'vysh');
      }
      final xdg = env['XDG_CONFIG_HOME'];
      final base = (xdg != null && xdg.isNotEmpty)
          ? xdg
          : _join(env['HOME'] ?? '.', '.config');
      return _join(base, 'vysh');
    } catch (_) {
      return 'vysh';
    }
  }

  static String _join(String a, String b) {
    if (kIsWeb) return '$a/$b';
    try {
      return '$a${Platform.pathSeparator}$b';
    } catch (_) {
      return '$a/$b';
    }
  }
}
