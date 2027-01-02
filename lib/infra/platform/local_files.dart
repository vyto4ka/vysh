import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../domain/models/local_file_failure.dart';
import '../storage/app_paths.dart';

/// Работа с локальными файлами и системными приложениями.
class LocalFiles {
  LocalFiles._();

  static String get _home {
    if (kIsWeb) return '/Downloads';
    try {
      final env = Platform.environment;
      return env['HOME'] ?? env['USERPROFILE'] ?? Directory.current.path;
    } catch (_) {
      return '/Downloads';
    }
  }

  static String join(String a, String b) {
    if (kIsWeb) return '$a/$b';
    try {
      return a.endsWith(Platform.pathSeparator)
          ? '$a$b'
          : '$a${Platform.pathSeparator}$b';
    } catch (_) {
      return '$a/$b';
    }
  }

  /// Виртуальный корень списка дисков на Windows (`C:\`, `D:\`, …).
  static const windowsDrivesRoot = r'\';

  /// Родительская папка для локального пути (на Windows `C:\` ведёт к списку дисков `\`).
  static String parentPath(String path) =>
      parentPathFor(path, windows: !kIsWeb && Platform.isWindows);

  @visibleForTesting
  static String parentPathFor(String path, {required bool windows}) {
    if (!windows) {
      final clean = path.length > 1 && path.endsWith('/')
          ? path.substring(0, path.length - 1)
          : path;
      final i = clean.lastIndexOf('/');
      return i <= 0 ? '/' : clean.substring(0, i);
    }
    var clean = path.replaceAll('/', '\\').trim();
    if (clean.isEmpty || clean == windowsDrivesRoot) return windowsDrivesRoot;
    while (clean.length > 3 && clean.endsWith('\\')) {
      clean = clean.substring(0, clean.length - 1);
    }
    if (RegExp(r'^[A-Za-z]:\\?$').hasMatch(clean)) {
      return windowsDrivesRoot;
    }
    final i = clean.lastIndexOf('\\');
    if (i < 0) return windowsDrivesRoot;
    if (i == 2 && clean[1] == ':') return '${clean.substring(0, 2)}\\';
    return i == 0 ? windowsDrivesRoot : clean.substring(0, i);
  }

  /// Является ли локальный путь самым верхним корнем (`/` на POSIX или `\` на Windows).
  static bool isRootPath(String path) =>
      isRootPathFor(path, windows: !kIsWeb && Platform.isWindows);

  @visibleForTesting
  static bool isRootPathFor(String path, {required bool windows}) {
    if (!windows) return path == '/';
    final clean = path.replaceAll('/', '\\').trim();
    return clean.isEmpty || clean == windowsDrivesRoot;
  }

  // ─── Общая папка Download на Android ────────────────────────────

  static const _filesChannel = MethodChannel('uwu.vyto4ka.vysh/local_files');

  /// Публичная Download: файл качается во временную папку и публикуется
  /// через MediaStore.Downloads (Android 10+) или копируется напрямую
  /// (Android 9-, с запросом разрешения). [subDir] - путь внутри Download,
  /// чтобы скачанная папка сохранила структуру.
  /// Возвращает URI опубликованного файла; при неудаче бросает исключение.
  static Future<String> saveToDownloads(
    String tempPath,
    String name, {
    String subDir = '',
    String? mimeType,
  }) async {
    try {
      final uri = await _filesChannel.invokeMethod<String>('saveToDownloads', {
        'tempPath': tempPath,
        'name': name,
        'subDir': subDir,
        'mimeType': mimeType,
      });
      if (uri == null) {
        throw const LocalFileFailure(LocalFileError.publishFailed);
      }
      return uri;
    } on PlatformException catch (e) {
      if (e.code == 'PERMISSION_DENIED') {
        throw const LocalFileFailure(LocalFileError.storagePermissionDenied);
      }
      throw LocalFileFailure(LocalFileError.publishFailed, {
        'detail': e.message ?? e.code,
      });
    }
  }

  /// Системный диалог «Сохранить как» (Android SAF ACTION_CREATE_DOCUMENT,
  /// iOS UIDocumentPickerViewController): пользователь выбирает место и имя
  /// файла, байты [bytes] записываются туда.
  /// Возвращает URI/путь сохранённого файла; null - пользователь отменил диалог.
  /// На других платформах/неудаче бросает исключение или возвращает null.
  static Future<String?> saveDocument(
    List<int> bytes,
    String suggestedName,
    String mimeType,
  ) async {
    if (kIsWeb || (!Platform.isAndroid && !Platform.isIOS)) return null;
    try {
      return await _filesChannel.invokeMethod<String>('saveDocument', {
        'bytes': Uint8List.fromList(bytes),
        'suggestedName': suggestedName,
        'mimeType': mimeType,
      });
    } on PlatformException catch (e) {
      if (e.code == 'PERMISSION_DENIED') {
        throw const LocalFileFailure(LocalFileError.storagePermissionDenied);
      }
      throw LocalFileFailure(LocalFileError.publishFailed, {
        'detail': e.message ?? e.code,
      });
    }
  }

  /// Есть ли на Android доступ ко всему хранилищу устройства (/storage/emulated/0).
  static Future<bool> hasStorageAccess() async {
    if (kIsWeb || !Platform.isAndroid) return true;
    try {
      return await _filesChannel.invokeMethod<bool>('hasStorageAccess') ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Запросить у пользователя доступ ко всем файлам на Android (MANAGE_EXTERNAL_STORAGE
  /// на Android 11+ или READ/WRITE_EXTERNAL_STORAGE на Android 8-10).
  static Future<bool> requestStorageAccess() async {
    if (kIsWeb || !Platform.isAndroid) return true;
    try {
      return await _filesChannel.invokeMethod<bool>('requestStorageAccess') ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Корень пользовательского хранилища Android (обычно `/storage/emulated/0`).
  static Future<String?> externalStorageRoot() async {
    if (kIsWeb || !Platform.isAndroid) return null;
    try {
      return await _filesChannel.invokeMethod<String>('externalStorageRoot');
    } catch (_) {
      return null;
    }
  }

  /// Отправить текст через системное меню «Поделиться» (Android и iOS).
  /// false - платформа так не умеет или отправка не удалась.
  static Future<bool> shareText(String text) async {
    if (kIsWeb || (!Platform.isAndroid && !Platform.isIOS)) return false;
    try {
      return await _filesChannel.invokeMethod<bool>('shareText', {
            'text': text,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  // ─── Безопасные локальные имена ─────────────────────────────────

  static const _windowsReserved = {
    'CON', 'PRN', 'AUX', 'NUL', //
    'COM1', 'COM2', 'COM3', 'COM4', 'COM5', 'COM6', 'COM7', 'COM8', 'COM9',
    'LPT1', 'LPT2', 'LPT3', 'LPT4', 'LPT5', 'LPT6', 'LPT7', 'LPT8', 'LPT9',
  };

  /// Имя файла с сервера → имя, которое можно безопасно создать локально.
  ///
  /// Имя приходит от сервера и не должно выводить за выбранную папку:
  /// на Linux `\` - обычный символ имени, а Windows считает его разделителем,
  /// так что `..\x` указывало бы в родительскую папку. Убираем разделители
  /// обеих систем, `.`/`..`, недопустимые в Windows символы (в том числе `:` -
  /// альтернативные потоки NTFS), управляющие символы и имена устройств.
  static String safeName(String remoteName) =>
      safeNameFor(remoteName, windows: !kIsWeb && Platform.isWindows);

  @visibleForTesting
  static String safeNameFor(String remoteName, {required bool windows}) {
    var name = remoteName.replaceAll(RegExp(r'[\x00-\x1f\x7f/\\]'), '_');
    if (windows) {
      name = name.replaceAll(RegExp(r'[<>:"|?*]'), '_');
      // Windows молча отбрасывает точки и пробелы в конце имени.
      name = name.replaceAll(RegExp(r'[. ]+$'), '');
      final stem = name.split('.').first.trim().toUpperCase();
      if (_windowsReserved.contains(stem)) name = '_$name';
    }
    if (name.isEmpty || name == '.' || name == '..') name = '_';
    return name;
  }

  /// Лежит ли [path] внутри [root] (после нормализации `.`/`..`).
  static bool isWithin(String root, String path) {
    if (kIsWeb) return true;
    String norm(String p) {
      final abs = File(p).absolute.path;
      final parts = <String>[];
      for (final s in abs.split(RegExp(r'[\\/]'))) {
        if (s.isEmpty || s == '.') continue;
        if (s == '..') {
          if (parts.isNotEmpty) parts.removeLast();
        } else {
          parts.add(Platform.isWindows ? s.toLowerCase() : s);
        }
      }
      return parts.join('/');
    }

    final r = norm(root);
    final p = norm(path);
    return p.startsWith('$r/');
  }

  /// [dir]/[name] с проверкой, что результат не выходит за [dir].
  static String childPath(String dir, String name) {
    final path = join(dir, name);
    if (!isWithin(dir, path)) {
      throw LocalFileFailure(LocalFileError.badRemoteName, {'name': name});
    }
    return path;
  }

  /// На Android качаем во временную папку (файл потом уходит в Download),
  /// на iOS - в `Documents/Downloads` (видима в приложении «Файлы»),
  /// на остальных - сразу в «Загрузки».
  static String defaultDownloadsDir() {
    if (kIsWeb) return 'Downloads';
    try {
      return defaultDownloadsDirFor(
        android: Platform.isAndroid,
        ios: Platform.isIOS,
        linux: Platform.isLinux,
        home: _home,
        systemTemp: Directory.systemTemp.path,
        iosDocumentsDir: AppPaths.iosDocumentsDir?.path,
        configDir: AppPaths.configDir.path,
      );
    } catch (_) {
      return 'Downloads';
    }
  }

  @visibleForTesting
  static String defaultDownloadsDirFor({
    required bool android,
    required bool ios,
    required bool linux,
    required String home,
    required String systemTemp,
    String? iosDocumentsDir,
    String? configDir,
  }) {
    if (android) {
      return systemTemp;
    }
    if (ios) {
      // Корень контейнера iOS (HOME) закрыт на запись; пишем в Documents/Downloads,
      // чтобы файлы сразу появлялись в «Файлы → На iPhone → vysh → Downloads».
      final base = (iosDocumentsDir != null && iosDocumentsDir.isNotEmpty)
          ? iosDocumentsDir
          : ((configDir != null && configDir.isNotEmpty)
                ? configDir
                : systemTemp);
      return join(base, 'Downloads');
    }
    if (linux) {
      // XDG_DOWNLOAD_DIR из ~/.config/user-dirs.dirs (бывает «Загрузки»).
      try {
        final f = File(join(home, '.config/user-dirs.dirs'));
        if (f.existsSync()) {
          final m = RegExp(
            r'^XDG_DOWNLOAD_DIR="(.+)"',
            multiLine: true,
          ).firstMatch(f.readAsStringSync());
          if (m != null) return m.group(1)!.replaceAll(r'$HOME', home);
        }
      } catch (_) {}
    }
    return join(home, 'Downloads');
  }

  /// Пути, уже отданные передачам в очереди, но ещё не созданные на диске.
  static final _reserved = <String>{};

  static String _key(String path) =>
      !kIsWeb && Platform.isWindows ? path.toLowerCase() : path;

  static bool _taken(String path) =>
      _reserved.contains(_key(path)) ||
      FileSystemEntity.typeSync(path, followLinks: false) !=
          FileSystemEntityType.notFound;

  /// Свободный путь в [dir] для имени с сервера: file.txt → file (1).txt,
  /// если такой файл/папка уже есть или занят другой передачей. Путь
  /// резервируется до [releasePath] - две параллельные загрузки одного
  /// имени не получат один и тот же файл.
  static String uniquePath(String dir, String remoteName) {
    final name = safeName(remoteName);
    if (kIsWeb) return join(dir, name);
    var candidate = childPath(dir, name);
    if (_taken(candidate)) {
      final dot = name.lastIndexOf('.');
      final base = dot > 0 ? name.substring(0, dot) : name;
      final ext = dot > 0 ? name.substring(dot) : '';
      for (var i = 1; ; i++) {
        candidate = childPath(dir, '$base ($i)$ext');
        if (!_taken(candidate)) break;
      }
    }
    _reserved.add(_key(candidate));
    return candidate;
  }

  /// Снять резерв с пути (передача закончилась или не началась).
  static void releasePath(String path) => _reserved.remove(_key(path));

  /// Временная папка для открытия файлов во внешнем редакторе.
  /// Заодно убирает такие папки старше суток: сразу после закрытия вкладки
  /// их не удаляем, чтобы не отобрать файл у ещё открытого редактора.
  static Future<Directory> editTempDir() => _tempDir('vysh-edit-');

  /// Временная папка для файлов, которые перетаскивают из панели SFTP в
  /// файловый менеджер: туда скачивается копия, оттуда её забирает получатель.
  static Future<Directory> dragTempDir() => _tempDir('vysh-drag-');

  static Future<Directory> _tempDir(String prefix) async {
    final base = Directory.systemTemp;
    try {
      final old = DateTime.now().subtract(const Duration(days: 1));
      await for (final e in base.list(followLinks: false)) {
        if (e is! Directory ||
            !e.path.split(RegExp(r'[\\/]')).last.startsWith(prefix)) {
          continue;
        }
        try {
          if ((await e.stat()).modified.isBefore(old)) {
            await e.delete(recursive: true);
          }
        } catch (_) {}
      }
    } catch (_) {}
    return base.createTemp(prefix);
  }

  /// Расширения, которые Windows по двойному клику запускает, а не открывает.
  static final windowsRunnable = RegExp(
    r'\.(exe|com|bat|cmd|ps1|psm1|vbs|vbe|js|jse|wsf|wsh|hta|msi|msp|msu|scr|pif|cpl|lnk|url|reg|jar|msc|scf|appref-ms|application|chm|iso|img|vhd|vhdx|inf|jnlp|appx|msix|search-ms|library-ms|settingcontent-ms|diagcab|py|pyw)$',
    caseSensitive: false,
  );

  /// Расширения, которые macOS открывает как исполняемые сценарии/пакеты.
  static final macosRunnable = RegExp(
    r'\.(command|tool|workflow|scpt|scptd|applescript|terminal|inetloc|pkg|mpkg|app|dmg|action|sh|zsh|bash|py)$',
    caseSensitive: false,
  );

  /// Расширения, которые Linux (xdg-open) может выполнить вместо просмотра.
  static final linuxRunnable = RegExp(
    r'\.(desktop|sh|bash|zsh|appimage|run|bin|py|pl|rb)$',
    caseSensitive: false,
  );

  /// Проверка, что URL использует безопасную схему http или https.
  static bool isSafeHttpUrl(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || !uri.hasScheme) return false;
    final scheme = uri.scheme.toLowerCase();
    return (scheme == 'https' || scheme == 'http') && uri.host.isNotEmpty;
  }

  /// Открыть файл или URL через Win32 `ShellExecuteW` напрямую без запуска
  /// `cmd.exe` или `powershell.exe` (не триггерит AMSI/EDR и не разбирает
  /// спецсимволы пути как команды оболочки).
  static void _winShellExecuteOpen(String path) {
    final ole32 = ffi.DynamicLibrary.open('ole32.dll');
    final alloc = ole32
        .lookupFunction<
          ffi.Pointer<ffi.Void> Function(ffi.Size),
          ffi.Pointer<ffi.Void> Function(int)
        >('CoTaskMemAlloc');
    final free = ole32
        .lookupFunction<
          ffi.Void Function(ffi.Pointer<ffi.Void>),
          void Function(ffi.Pointer<ffi.Void>)
        >('CoTaskMemFree');
    final shell32 = ffi.DynamicLibrary.open('shell32.dll');
    final shellExecute = shell32
        .lookupFunction<
          ffi.IntPtr Function(
            ffi.IntPtr,
            ffi.Pointer<ffi.Uint16>,
            ffi.Pointer<ffi.Uint16>,
            ffi.Pointer<ffi.Uint16>,
            ffi.Pointer<ffi.Uint16>,
            ffi.Int32,
          ),
          int Function(
            int,
            ffi.Pointer<ffi.Uint16>,
            ffi.Pointer<ffi.Uint16>,
            ffi.Pointer<ffi.Uint16>,
            ffi.Pointer<ffi.Uint16>,
            int,
          )
        >('ShellExecuteW');

    ffi.Pointer<ffi.Uint16> allocUtf16(String s) {
      final units = s.codeUnits;
      final ptr = alloc((units.length + 1) * 2).cast<ffi.Uint16>();
      if (ptr == ffi.nullptr) {
        throw const LocalFileFailure(LocalFileError.openFailed, {
          'detail': 'CoTaskMemAlloc failed',
        });
      }
      final view = ptr.asTypedList(units.length + 1);
      view.setAll(0, units);
      view[units.length] = 0;
      return ptr;
    }

    final op = allocUtf16('open');
    final target = allocUtf16(path);
    try {
      // SW_SHOWNORMAL = 1; возврат > 32 означает успех по документации Win32.
      final rc = shellExecute(0, op, target, ffi.nullptr, ffi.nullptr, 1);
      if (rc <= 32) {
        throw LocalFileFailure(LocalFileError.openFailed, {
          'detail': 'ShellExecuteW error $rc',
        });
      }
    } finally {
      free(op.cast());
      free(target.cast());
    }
  }

  /// Открыть файл программой по умолчанию. Бросает исключение при ошибке.
  ///
  /// Windows: прямой вызов Win32 `ShellExecuteW` без `cmd`/`powershell` —
  /// имя файла с сервера не разбирается как код оболочки и не запускает
  /// лишние дочерние процессы.
  static Future<void> openWithSystem(String path) async {
    if (kIsWeb) return;
    final url = isSafeHttpUrl(path);
    if (Platform.isWindows) {
      // «Открыть» такой файл значит запустить его - скрипт с сервера
      // выполнился бы здесь. Показываем текст.
      if (!url && windowsRunnable.hasMatch(path)) {
        await Process.start('notepad.exe', [
          path,
        ], mode: ProcessStartMode.detached);
        return;
      }
      _winShellExecuteOpen(path);
    } else if (Platform.isAndroid || Platform.isIOS) {
      if (url && Platform.isIOS) {
        await openUrl(path);
        return;
      }
      try {
        await _filesChannel.invokeMethod<bool>('openFile', {'path': path});
      } on PlatformException catch (e) {
        throw LocalFileFailure(LocalFileError.openFailed, {
          'detail': e.message ?? e.code,
        });
      }
    } else if (Platform.isMacOS) {
      if (!url && macosRunnable.hasMatch(path)) {
        await Process.start('open', [
          '-t',
          '--',
          path,
        ], mode: ProcessStartMode.detached);
        return;
      }
      await Process.start('open', [
        '--',
        path,
      ], mode: ProcessStartMode.detached);
    } else if (Platform.isLinux) {
      if (!url && linuxRunnable.hasMatch(path)) {
        throw const LocalFileFailure(LocalFileError.openFailed, {
          'detail': 'Executable file type is blocked from system open',
        });
      }
      await Process.start('xdg-open', [path], mode: ProcessStartMode.detached);
    }
  }

  /// Открыть ссылку http(s) в браузере или системном приложении.
  /// На Android и iOS openWithSystem не запускает процессы - используем нативный канал.
  static Future<void> openUrl(String url) async {
    if (kIsWeb) return;
    if (!isSafeHttpUrl(url)) {
      throw const LocalFileFailure(LocalFileError.openFailed, {
        'detail': 'Unsupported URL scheme',
      });
    }
    if (Platform.isAndroid || Platform.isIOS) {
      await _filesChannel.invokeMethod('openUrl', {'url': url});
      return;
    }
    await openWithSystem(url);
  }

  /// Запустить системный установщик APK (Android): показывается диалог
  /// «Обновить это приложение?». [path] - скачанный .apk.
  static Future<void> installApk(String path) async {
    if (kIsWeb || !Platform.isAndroid) return;
    await _filesChannel.invokeMethod('installApk', {'path': path});
  }

  /// Показать файл/папку в файловом менеджере.
  static Future<void> reveal(String path) async {
    if (kIsWeb) return;
    try {
      if (Platform.isWindows) {
        final isDir = await Directory(path).exists();
        await Process.start(
          'explorer.exe',
          isDir ? [path] : ['/select,"$path"'],
          mode: ProcessStartMode.detached,
        );
      } else if (Platform.isAndroid || Platform.isIOS) {
        // Файловый менеджер/шаринг открываем через платформенный канал:
        // Process.start на Android и iOS не работает.
        await _filesChannel.invokeMethod('revealPath', {'path': path});
      } else if (Platform.isMacOS) {
        final isDir = await Directory(path).exists();
        await Process.start(
          'open',
          isDir ? ['--', path] : ['-R', '--', path],
          mode: ProcessStartMode.detached,
        );
      } else if (Platform.isLinux) {
        final target = await Directory(path).exists()
            ? path
            : File(path).parent.path;
        await openWithSystem(target);
      }
    } catch (_) {}
  }
}
