import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../infra/platform/capabilities.dart';
import '../../infra/platform/local_files.dart';
import '../../l10n/app_strings.dart';
import '../../domain/ports/sftp.dart';
import '../terminal/terminal_session.dart';
import '../controllers/transfer_queue.dart';
import 'file_copy.dart';
import 'sftp_clipboard.dart';
import '../../infra/platform/local_file_session.dart';

/// Ответ на вопрос о файлах, которые уже есть на сервере:
/// true - заменить, false - пропустить их, null - отменить загрузку.
typedef ConfirmOverwrite = Future<bool?> Function(List<String> names);

/// Высокоуровневые SFTP-действия вкладки: загрузка файлов и папок,
/// скачивание, «открыть локально» с автозагрузкой изменений.
///
/// Методы возвращаются, когда задачи поставлены в очередь; результат самих
/// передач виден в очереди (и в колбэках onFileDone/onUploaded).
class SftpActions {
  SftpActions({
    required this.tabId,
    required this.session,
    required this.queue,
    required this.downloadsDir,
  });

  final String tabId;
  final TerminalSession session;
  final TransferQueue queue;
  final String downloadsDir;

  Future<SftpSession> get _sftp => session.sftp();

  // ─── Загрузка на сервер ───────────────────────────────────────────

  /// Загрузить локальные файлы и папки (рекурсивно) в [remoteDir].
  /// Если файлы с такими именами уже есть, спрашивает [confirmOverwrite]
  /// Без обработчика конфликт отменяет копирование. Папки сливаются.
  Future<void> uploadPaths(
    List<String> localPaths,
    String remoteDir, {
    void Function()? onAllQueued,
    void Function()? onFileDone,
    ConfirmOverwrite? confirmOverwrite,
    ResolveCopyConflict? resolveConflict,
  }) async {
    final sftp = await _sftp;
    const local = LocalFileSession();
    final entries = [for (final path in localPaths) await local.stat(path)];
    final total = await estimateTransferBytes(local, entries);
    queue.enqueue(
      tabId: tabId,
      direction: TransferDirection.upload,
      name: entries.map((e) => e.name).join(', '),
      localPath: localPaths.firstOrNull ?? '',
      remotePath: remoteDir,
      total: total,
      run: (cancel, progress) async {
        final copy = FileCopy(
          source: local,
          target: sftp,
          cancel: cancel,
          progress: progress,
          resolve: (path) async {
            if (resolveConflict != null) return resolveConflict(path);
            final answer = await confirmOverwrite?.call([path]);
            return CopyDecision(
              answer == true
                  ? CopyChoice.replace
                  : answer == false
                  ? CopyChoice.skip
                  : CopyChoice.cancel,
            );
          },
        );
        for (final entry in entries) {
          await copy.copy(entry, copy.child(remoteDir, entry.name));
          onFileDone?.call();
        }
      },
    );
    onAllQueued?.call();
  }

  String _enqueueUpload(
    SftpSession sftp,
    File file,
    String remote,
    void Function()? onDone, {
    void Function()? onSettled,
  }) {
    final size = file.existsSync() ? file.lengthSync() : 0;
    return queue.enqueue(
      tabId: tabId,
      direction: TransferDirection.upload,
      name: remoteBasename(remote),
      localPath: file.path,
      remotePath: remote,
      total: size,
      run: (cancel, progress) =>
          sftp.upload(file, remote, cancel: cancel, onProgress: progress),
      onDone: onDone,
      onSettled: onSettled,
    );
  }

  // ─── Скачивание ──────────────────────────────────────────────────

  /// Скачать файлы и папки (рекурсивно) в папку загрузок.
  /// Возвращает локальный путь первого элемента (для «показать в папке»).
  Future<String?> download(
    List<RemoteEntry> entries, {
    String? targetDir,
    ResolveCopyConflict? resolveConflict,
  }) async {
    final sftp = await _sftp;
    var dir = targetDir ?? downloadsDir;
    // Целевая папка может быть недоступна (удалена, диск отвалился, путь
    // из настроек остался от другой машины) - тогда скачиваем в системную
    // «Загрузки». Если и она недоступна, ошибка всплывёт от передачи.
    try {
      await Directory(dir).create(recursive: true);
    } catch (_) {
      final fallback = LocalFiles.defaultDownloadsDir();
      if (fallback != dir) {
        await Directory(fallback).create(recursive: true);
        dir = fallback;
      } else {
        rethrow;
      }
    }
    if (resolveConflict != null &&
        !PlatformCapabilities.sharedDownloads &&
        entries.isNotEmpty) {
      const local = LocalFileSession();
      final destination = dir;
      final total = await estimateTransferBytes(sftp, entries);
      queue.enqueue(
        tabId: tabId,
        direction: TransferDirection.download,
        name: entries.map((e) => e.name).join(', '),
        localPath: dir,
        remotePath: entries.first.path,
        total: total,
        run: (cancel, progress) async {
          final copy = FileCopy(
            source: sftp,
            target: local,
            cancel: cancel,
            progress: progress,
            resolve: resolveConflict,
          );
          for (final e in entries) {
            await copy.copy(e, copy.child(destination, e.name));
          }
        },
      );
      return LocalFiles.childPath(dir, LocalFiles.safeName(entries.first.name));
    }
    String? first;
    for (final e in entries) {
      final local = LocalFiles.uniquePath(dir, e.name);
      first ??= local;
      if (e.isDir) {
        try {
          final folder = Directory(local);
          await _downloadDir(
            sftp,
            e.path,
            folder,
            subDir: folder.path.split(RegExp(r'[\\/]')).last,
          );
        } finally {
          LocalFiles.releasePath(local);
        }
      } else {
        _enqueueDownload(sftp, e, File(local), publishTo: '');
      }
    }
    return first;
  }

  Future<void> _downloadDir(
    SftpSession sftp,
    String remote,
    Directory local, {
    required String subDir,
  }) async {
    await local.create(recursive: true);
    for (final e in await sftp.list(remote)) {
      // Имена с сервера могут совпасть после очистки (`a:b` и `a_b` на
      // Windows) - поэтому тоже через uniquePath.
      final target = LocalFiles.uniquePath(local.path, e.name);
      final childName = target.split(RegExp(r'[\\/]')).last;
      if (e.isDir && !e.isLink) {
        try {
          await _downloadDir(
            sftp,
            e.path,
            Directory(target),
            subDir: '$subDir/$childName',
          );
        } finally {
          LocalFiles.releasePath(target);
        }
      } else if (!e.isDir) {
        _enqueueDownload(sftp, e, File(target), publishTo: subDir);
      } else {
        LocalFiles.releasePath(target);
      }
    }
  }

  /// [publishTo] - на Android файл после скачивания публикуется в общую
  /// Download (в эту подпапку); null - не публиковать (локальное редактирование).
  String _enqueueDownload(
    SftpSession sftp,
    RemoteEntry e,
    File local, {
    String? publishTo,
    FutureOr<void> Function()? onDone,
    void Function(Object error)? onError,
    void Function()? onSettled,
  }) {
    // Качаем во временный `.part` рядом: под окончательным именем файл
    // появляется только целым.
    final part = File('${local.path}.vysh-part');
    return queue.enqueue(
      tabId: tabId,
      direction: TransferDirection.download,
      name: e.name,
      localPath: local.path,
      remotePath: e.path,
      total: e.size,
      run: (cancel, progress) async {
        try {
          await sftp.download(
            e.path,
            part,
            cancel: cancel,
            onProgress: progress,
          );
          if (cancel.isCancelled) throw const TransferCancelled();
          await part.rename(local.path);
        } catch (err) {
          onError?.call(err);
          // Недокачанный файл не оставляем.
          try {
            if (await part.exists()) await part.delete();
          } catch (_) {}
          rethrow;
        }
        if (publishTo != null && PlatformCapabilities.sharedDownloads) {
          // На Android файл лежит во временной папке - переносим в общую
          // Download. Не получилось - это ошибка задачи, а не «готово».
          final published = await LocalFiles.saveToDownloads(
            local.path,
            local.path.split(RegExp(r'[\\/]')).last,
            subDir: publishTo,
          );
          queue.setPublished(tabId, local.path, published);
        }
      },
      onDone: onDone,
      onSettled: () {
        LocalFiles.releasePath(local.path);
        onSettled?.call();
      },
    );
  }

  // ─── Перетаскивание в файловый менеджер ──────────────────────────

  /// Скачать файл или папку во временную папку для перетаскивания.
  /// Передачи видны в очереди как обычные скачивания; [DragDownload.path]
  /// завершается, когда скачано всё, или ошибкой, если что-то не вышло.
  DragDownload downloadForDrag(RemoteEntry e) {
    final drag = DragDownload._(queue);
    drag.path = () async {
      final sftp = await _sftp;
      final dir = await LocalFiles.dragTempDir();
      final local = LocalFiles.childPath(dir.path, LocalFiles.safeName(e.name));
      final waits = <Future<void>>[];
      if (e.isDir) {
        await _dragDir(sftp, drag, e.path, Directory(local), waits);
      } else {
        waits.add(_dragFile(sftp, drag, e, File(local)));
      }
      await Future.wait(waits);
      if (drag._cancelled) throw const TransferCancelled();
      return local;
    }();
    // Ошибку забирает тот, кто ждёт path; без ожидания она не должна
    // всплыть необработанной.
    drag.path.ignore();
    return drag;
  }

  Future<void> _dragDir(
    SftpSession sftp,
    DragDownload drag,
    String remote,
    Directory local,
    List<Future<void>> waits,
  ) async {
    await local.create(recursive: true);
    for (final e in await sftp.list(remote)) {
      if (drag._cancelled) return;
      final target = LocalFiles.childPath(
        local.path,
        LocalFiles.safeName(e.name),
      );
      if (e.isDir && !e.isLink) {
        await _dragDir(sftp, drag, e.path, Directory(target), waits);
      } else if (!e.isDir) {
        waits.add(_dragFile(sftp, drag, e, File(target)));
      }
    }
  }

  Future<void> _dragFile(
    SftpSession sftp,
    DragDownload drag,
    RemoteEntry e,
    File local,
  ) {
    final done = Completer<void>();
    var ok = false;
    Object? failure;
    final id = _enqueueDownload(
      sftp,
      e,
      local,
      onDone: () => ok = true,
      onError: (err) => failure = err,
      onSettled: () {
        if (done.isCompleted) return;
        ok
            ? done.complete()
            : done.completeError(failure ?? const TransferCancelled());
      },
    );
    drag._ids.add(id);
    return done.future;
  }

  // ─── Открыть локально ────────────────────────────────────────────

  /// Скачать во временную папку, открыть программой по умолчанию и
  /// заливать обратно при каждом сохранении. [onUploaded] - уведомление,
  /// [onError] - автозагрузка не удалась или остановлена.
  Future<void> openLocally(
    RemoteEntry e, {
    required void Function(String name) onUploaded,
    required void Function(String Function(AppStrings s) message) onError,
  }) async {
    final sftp = await _sftp;
    // Автозагрузка привязана к этому серверу: если хост в редакторе
    // направят на другой адрес, правки туда не уйдут.
    final target = session.target;
    final dir = await LocalFiles.editTempDir();
    final local = File(
      LocalFiles.childPath(dir.path, LocalFiles.safeName(e.name)),
    );

    _enqueueDownload(
      sftp,
      e,
      local,
      onDone: () async {
        await LocalFiles.openWithSystem(local.path);
        if (session.isDisposed || session.target != target) return;
        final edit = _LocalEdit(
          actions: this,
          entry: e,
          local: local,
          dir: dir,
          target: target,
          onUploaded: onUploaded,
          onError: onError,
        );
        await edit.start();
        session.addLocalEdit(edit);
      },
    );
  }
}

/// Наблюдение за локальной копией файла и заливка изменений на сервер.
/// Владеет подпиской и таймером; закрывается вместе с сессией или при
/// смене цели подключения.
class _LocalEdit implements LocalEditHandle {
  _LocalEdit({
    required this.actions,
    required this.entry,
    required this.local,
    required this.dir,
    required this.target,
    required this.onUploaded,
    required this.onError,
  });

  final SftpActions actions;
  final RemoteEntry entry;
  final File local;
  final Directory dir;
  final String target;
  final void Function(String name) onUploaded;
  final void Function(String Function(AppStrings s) message) onError;

  StreamSubscription<FileSystemEvent>? _sub;
  Timer? _debounce;
  late DateTime _lastModified;
  bool _closed = false;
  bool _uploading = false;

  String get _fileName => local.path.split(RegExp(r'[\\/]')).last;

  Future<void> start() async {
    _lastModified = await local.lastModified();
    _sub = dir.watch().listen(
      (event) {
        if (_closed) return;
        final name = event.path.split(RegExp(r'[\\/]')).last;
        final destName = event is FileSystemMoveEvent
            ? event.destination?.split(RegExp(r'[\\/]')).last
            : null;
        if (name != _fileName && destName != _fileName) {
          return;
        }
        _debounce?.cancel();
        _debounce = Timer(const Duration(milliseconds: 700), _check);
      },
      onError: (Object e) {
        onError((s) => s.editWatchFailed(entry.name, e));
        close();
      },
    );
  }

  Future<void> _check() async {
    if (_closed) return;
    final session = actions.session;
    if (session.isDisposed || session.target != target) {
      onError((s) => s.editTargetChanged(entry.name));
      close();
      return;
    }
    // Одна загрузка за раз: иначе более старая могла бы закончиться позже
    // и затереть на сервере новую. Сохранения за время загрузки догонит
    // повторная проверка по её окончании.
    if (_uploading) return;
    final DateTime m;
    try {
      if (!await local.exists()) return;
      m = await local.lastModified();
    } on FileSystemException {
      return;
    }
    if (!m.isAfter(_lastModified)) return;
    _lastModified = m;
    _uploading = true;
    try {
      final sftp = await session.sftp();
      if (_closed) return;
      actions._enqueueUpload(
        sftp,
        local,
        entry.path,
        () => onUploaded(entry.name),
        onSettled: () {
          _uploading = false;
          _check();
        },
      );
    } catch (e) {
      _uploading = false;
      onError((s) => s.editUploadFailed(entry.name, e));
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _debounce?.cancel();
    _sub?.cancel();
    actions.session.removeLocalEdit(this);
  }
}

/// Скачивание для перетаскивания: путь к копии и отмена всех её передач.
class DragDownload {
  DragDownload._(this._queue);

  final TransferQueue _queue;
  final _ids = <String>[];
  bool _cancelled = false;

  /// Локальный путь скачанного файла или папки.
  late final Future<String> path;

  /// Перетаскивание отменили: остановить ещё идущие передачи.
  void cancel() {
    _cancelled = true;
    for (final id in _ids) {
      _queue.cancel(id);
    }
  }
}

enum SftpTextEditError { tooLarge, binary }

class SftpTextEditException implements Exception {
  const SftpTextEditException(this.error);
  final SftpTextEditError error;
}

/// Максимальный размер файла для встроенного текстового редактора (2 МБ).
const sftpMaxTextBytes = 2 * 1024 * 1024;

/// Оценить суммарный объём файлов (и содержимого папок с лимитом обхода,
/// чтобы не задерживать старт на гигантских деревьях).
Future<int> estimateTransferBytes(
  SftpSession source,
  List<RemoteEntry> entries, {
  int maxDirReads = 120,
}) async {
  var total = 0;
  var dirReads = 0;
  Future<void> walk(RemoteEntry e) async {
    if (!e.isDir) {
      total += e.size;
      return;
    }
    if (e.isLink || dirReads >= maxDirReads) return;
    dirReads++;
    try {
      for (final child in await source.list(e.path)) {
        await walk(child);
      }
    } catch (_) {}
  }

  for (final e in entries) {
    await walk(e);
  }
  return total;
}

/// Создать пустой файл [targetPath], не перезаписывая существующий.
Future<void> createEmptySftpFile(SftpSession sftp, String targetPath) async {
  var exists = false;
  try {
    await sftp.stat(targetPath);
    exists = true;
  } on SftpFailure catch (e) {
    if (e.code != SftpFailureCode.noSuchFile) rethrow;
  }
  if (exists) throw const SftpFailure(SftpFailureCode.exists);

  final tempDir = await Directory.systemTemp.createTemp('vysh-empty-');
  try {
    final emptyFile = File('${tempDir.path}${Platform.pathSeparator}empty');
    await emptyFile.writeAsBytes(const []);
    await sftp.upload(
      emptyFile,
      targetPath,
      cancel: CancelToken(),
      onProgress: (_) {},
    );
  } finally {
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  }
}

/// Скачать и декодировать текстовый файл (проверяя размер и отсутствие NUL-байт).
Future<String> readSftpTextFile(
  SftpSession sftp,
  RemoteEntry entry, {
  CancelToken? cancel,
  int maxBytes = sftpMaxTextBytes,
}) async {
  if (entry.size > maxBytes) {
    throw const SftpTextEditException(SftpTextEditError.tooLarge);
  }
  final tempDir = await Directory.systemTemp.createTemp('vysh-text-read-');
  try {
    final tempFile = File('${tempDir.path}${Platform.pathSeparator}content');
    await sftp.download(
      entry.path,
      tempFile,
      cancel: cancel ?? CancelToken(),
      onProgress: (_) {},
    );
    final bytes = await tempFile.readAsBytes();
    if (bytes.length > maxBytes) {
      throw const SftpTextEditException(SftpTextEditError.tooLarge);
    }
    final probeLen = bytes.length < 8192 ? bytes.length : 8192;
    for (var i = 0; i < probeLen; i++) {
      if (bytes[i] == 0) {
        throw const SftpTextEditException(SftpTextEditError.binary);
      }
    }
    return utf8.decode(bytes, allowMalformed: true);
  } finally {
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  }
}

/// Сохранить изменённый текст обратно в [targetPath] атомарно через upload.
Future<void> writeSftpTextFile(
  SftpSession sftp,
  String targetPath,
  String content, {
  CancelToken? cancel,
}) async {
  final tempDir = await Directory.systemTemp.createTemp('vysh-text-write-');
  try {
    final tempFile = File('${tempDir.path}${Platform.pathSeparator}content');
    await tempFile.writeAsBytes(utf8.encode(content), flush: true);
    await sftp.upload(
      tempFile,
      targetPath,
      cancel: cancel ?? CancelToken(),
      onProgress: (_) {},
    );
  } finally {
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  }
}

/// Рекурсивное удаление записей с поддержкой отмены [cancel].
Future<void> deleteSftpEntries(
  SftpSession sftp,
  List<RemoteEntry> entries, {
  CancelToken? cancel,
}) async {
  Future<void> removeOne(RemoteEntry e) async {
    if (cancel?.isCancelled == true) throw const TransferCancelled();
    if (e.isDir && !e.isLink) {
      for (final child in await sftp.list(e.path)) {
        await removeOne(child);
      }
      if (cancel?.isCancelled == true) throw const TransferCancelled();
      await sftp.removeDir(e.path);
    } else {
      await sftp.removeFile(e.path);
    }
  }

  for (final e in entries) {
    await removeOne(e);
  }
}

/// Вставить записи из [clip] в [targetDir] на [target] (поддерживает как
/// мгновенное перемещение внутри одной ФС, так и копирование между серверами).
Future<void> pasteSftpClipboard({
  required SftpClipboardData clip,
  required String targetIdentity,
  required SftpSession target,
  required String targetDir,
  required String Function(String dir, String name) joinPath,
  required String tabId,
  required TransferQueue queue,
  required ResolveCopyConflict resolveConflict,
  void Function()? onSettled,
  void Function(int copied, int skipped)? onCompleted,
}) async {
  void checkEntryName(String name) {
    if (name.isEmpty ||
        name == '.' ||
        name == '..' ||
        name.contains('/') ||
        name.contains('\\') ||
        name.contains('\x00')) {
      throw const SftpFailure(SftpFailureCode.failed, {
        'detail': 'Invalid file name',
      });
    }
  }

  final sameFs = clip.sourceIdentity == targetIdentity;
  if (clip.cut && sameFs) {
    // Быстрое атомарное перемещение на одной и той же ФС (кроме вставки в ту же папку).
    var allMovedFast = true;
    for (final e in clip.entries) {
      checkEntryName(e.name);
      final dest = joinPath(targetDir, e.name);
      if (dest == e.path) continue;
      if (e.isDir &&
          (targetDir == e.path ||
              targetDir.startsWith('${e.path}/') ||
              targetDir.startsWith('${e.path}\\'))) {
        continue;
      }
      try {
        await target.stat(dest);
        allMovedFast = false;
        break;
      } on SftpFailure catch (err) {
        if (err.code != SftpFailureCode.noSuchFile) {
          allMovedFast = false;
          break;
        }
      }
    }
    if (allMovedFast) {
      var moved = 0;
      for (final e in clip.entries) {
        checkEntryName(e.name);
        final dest = joinPath(targetDir, e.name);
        if (dest == e.path) continue;
        if (e.isDir &&
            (targetDir == e.path ||
                targetDir.startsWith('${e.path}/') ||
                targetDir.startsWith('${e.path}\\'))) {
          continue;
        }
        await target.rename(e.path, dest);
        moved++;
      }
      onCompleted?.call(moved, 0);
      onSettled?.call();
      return;
    }
  }

  final source = await clip.openSource();
  final total = await estimateTransferBytes(source, clip.entries);
  queue.enqueue(
    tabId: tabId,
    direction: TransferDirection.upload,
    name: clip.entries.map((e) => e.name).join(', '),
    localPath: '',
    remotePath: targetDir,
    total: total,
    run: (cancel, progress) async {
      final copier = FileCopy(
        source: source,
        sameFilesystem: sameFs,
        target: target,
        cancel: cancel,
        progress: progress,
        resolve: resolveConflict,
      );
      for (final entry in clip.entries) {
        final dest = copier.child(targetDir, entry.name);
        if (sameFs && dest == entry.path && !clip.cut) {
          // Дублирование файла/папки в той же директории («имя (2)»).
          final copy = FileCopy(
            source: source,
            sameFilesystem: true,
            target: target,
            cancel: cancel,
            progress: progress,
            resolve: (_) async => const CopyDecision(CopyChoice.keepBoth),
          );
          await copy.copy(entry, dest);
          copier.copied += copy.copied;
          continue;
        }
        final prevCopied = copier.copied;
        final prevSkipped = copier.skipped;
        await copier.copy(entry, dest);
        if (clip.cut &&
            dest != entry.path &&
            copier.skipped == prevSkipped &&
            copier.copied > prevCopied) {
          await deleteSftpEntries(source, [entry], cancel: cancel);
        }
      }
      onCompleted?.call(copier.copied, copier.skipped);
    },
    onSettled: onSettled,
  );
}
