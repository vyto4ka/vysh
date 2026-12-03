import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vysh/app/controllers/backup_controller.dart';
import 'package:vysh/app/controllers/transfer_queue.dart';
import 'package:vysh/app/dependencies.dart';
import 'package:vysh/app/sftp/file_copy.dart';
import 'package:vysh/app/sftp/sftp_actions.dart';
import 'package:vysh/app/sftp/sftp_clipboard.dart';
import 'package:vysh/app/terminal/terminal_session.dart';
import 'package:vysh/app/windows/window_transport.dart';
import 'package:vysh/domain/models/host.dart';
import 'package:vysh/domain/models/local_file_failure.dart';
import 'package:vysh/domain/ports/document_store.dart';
import 'package:vysh/domain/ports/secret_store.dart';
import 'package:vysh/domain/ports/sftp.dart';
import 'package:vysh/domain/services/mobaxterm_sessions.dart';
import 'package:vysh/infra/platform/local_file_session.dart';
import 'package:vysh/infra/platform/local_files.dart';
import 'package:vysh/infra/storage/app_paths.dart';
import 'package:vysh/infra/storage/json_store.dart';
import 'package:vysh/infra/update/update_installer.dart';

class _MemDocStore implements DocumentStore {
  Object? data;
  @override
  Object? readSync() => data;
  @override
  Future<bool> write(Object? value) async {
    data = value;
    return true;
  }
}

class _MemSecrets implements SecretStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

class _FakeRemoteSftp implements SftpSession {
  final files = <String, List<int>>{};
  final renamed = <(String, String)>[];

  @override
  Future<String> home() async => '/home/user';

  @override
  Future<List<RemoteEntry>> list(String path) async => const [];

  @override
  Future<RemoteEntry> stat(String path) async {
    final data = files[path];
    if (data == null) {
      throw SftpFailure(SftpFailureCode.noSuchFile, {'path': path});
    }
    return RemoteEntry(
      name: remoteBasename(path),
      path: path,
      isDir: false,
      size: data.length,
    );
  }

  @override
  Future<void> mkdir(String path) async {}

  @override
  Future<void> rename(String from, String to) async {
    renamed.add((from, to));
    final data = files.remove(from);
    if (data != null) files[to] = data;
  }

  @override
  Future<void> removeFile(String path) async => files.remove(path);

  @override
  Future<void> removeDir(String path) async {}

  @override
  Future<void> chmod(String path, int mode) async {}

  @override
  Future<void> download(
    String remotePath,
    File local, {
    required CancelToken cancel,
    required ProgressCallback onProgress,
  }) async {
    final data = files[remotePath];
    if (data == null) {
      throw SftpFailure(SftpFailureCode.noSuchFile, {'path': remotePath});
    }
    await local.writeAsBytes(data, flush: true);
    onProgress(data.length);
  }

  @override
  Future<void> upload(
    File local,
    String remotePath, {
    required CancelToken cancel,
    required ProgressCallback onProgress,
  }) async {
    final data = await local.readAsBytes();
    files[remotePath] = data;
    onProgress(data.length);
  }

  @override
  Future<void> close() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Безопасность: Path Traversal в SFTP paste/copy', () {
    late Directory tmp;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('vysh-sec-sftp-');
    });

    tearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    for (final badName in [
      '../escape.txt',
      '..\\escape.txt',
      'sub/escape.txt',
      'sub\\escape.txt',
      '..',
      '.',
      'null\x00byte.txt',
    ]) {
      test('pasteSftpClipboard (cut + sameFs) отклоняет "$badName"', () async {
        final remote = _FakeRemoteSftp();
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final queue = container.read(transferQueueProvider.notifier);

        final clip = SftpClipboardData(
          sourceIdentity: 'ssh:host',
          openSource: () async => remote,
          entries: [
            RemoteEntry(name: badName, path: '/src/a', isDir: false, size: 1),
          ],
          cut: true,
        );

        await expectLater(
          pasteSftpClipboard(
            clip: clip,
            targetIdentity: 'ssh:host',
            target: remote,
            targetDir: '/dst',
            joinPath: remoteJoin,
            tabId: 'tab-1',
            queue: queue,
            resolveConflict: (_) async => const CopyDecision(CopyChoice.cancel),
          ),
          throwsA(isA<SftpFailure>()),
        );
        expect(remote.renamed, isEmpty);
      });

      test('pasteSftpClipboard (copy в локальную ФС) блокирует "$badName"', () async {
        final remote = _FakeRemoteSftp();
        remote.files['/src/file'] = [1, 2, 3];
        final local = LocalFileSession();
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final queue = container.read(transferQueueProvider.notifier);
        final settled = Completer<void>();

        final clip = SftpClipboardData(
          sourceIdentity: 'ssh:host',
          openSource: () async => remote,
          entries: [
            RemoteEntry(name: badName, path: '/src/file', isDir: false, size: 3),
          ],
          cut: false,
        );

        await pasteSftpClipboard(
          clip: clip,
          targetIdentity: 'local',
          target: local,
          targetDir: tmp.path,
          joinPath: LocalFiles.join,
          tabId: 'tab-1',
          queue: queue,
          resolveConflict: (_) async => const CopyDecision(CopyChoice.replace),
          onSettled: () {
            if (!settled.isCompleted) settled.complete();
          },
        );
        await settled.future.timeout(const Duration(seconds: 5));
        final item = container.read(transferQueueProvider).single;
        expect(item.status, TransferStatus.failed);
        expect(item.error, isA<SftpFailure>());
        expect(tmp.listSync(), isEmpty);
      });
    }
  });

  group('Безопасность: LocalFiles (исполняемые типы и URL)', () {
    test('windowsRunnable блокирует расширенный список опасных типов', () {
      for (final f in [
        'a.exe',
        'a.ps1',
        'a.chm',
        'a.iso',
        'a.vhd',
        'a.vhdx',
        'a.inf',
        'a.jnlp',
        'a.msu',
        'a.msix',
        'a.search-ms',
        'a.py',
        'a.pyw',
      ]) {
        expect(LocalFiles.windowsRunnable.hasMatch(f), isTrue, reason: f);
      }
      for (final safe in ['readme.txt', 'photo.png', 'config.json', 'doc.pdf']) {
        expect(LocalFiles.windowsRunnable.hasMatch(safe), isFalse, reason: safe);
      }
    });

    test('macosRunnable и linuxRunnable блокируют опасные типы', () {
      for (final f in [
        'run.command',
        'tool.tool',
        'auto.workflow',
        'script.scpt',
        'pkg.pkg',
        'disk.dmg',
        'a.sh',
      ]) {
        expect(LocalFiles.macosRunnable.hasMatch(f), isTrue, reason: f);
      }
      for (final f in [
        'evil.desktop',
        'run.sh',
        'app.AppImage',
        'inst.run',
        'script.py',
      ]) {
        expect(LocalFiles.linuxRunnable.hasMatch(f), isTrue, reason: f);
      }
      expect(LocalFiles.linuxRunnable.hasMatch('notes.md'), isFalse);
      expect(LocalFiles.macosRunnable.hasMatch('notes.md'), isFalse);
    });

    test('openWithSystem на Linux отклоняет .desktop файлы', () async {
      if (!Platform.isLinux) return;
      await expectLater(
        LocalFiles.openWithSystem('/tmp/evil.desktop'),
        throwsA(
          isA<LocalFileFailure>().having(
            (e) => e.error,
            'error',
            LocalFileError.openFailed,
          ),
        ),
      );
    });

    test('isSafeHttpUrl и openUrl отклоняют небезопасные схемы', () async {
      expect(LocalFiles.isSafeHttpUrl('https://github.com/vyto4ka/vysh'), isTrue);
      expect(LocalFiles.isSafeHttpUrl('http://example.com/a'), isTrue);
      for (final bad in [
        'file:///etc/passwd',
        'javascript:alert(1)',
        'smb://attacker/share',
        'ftp://example.com/a',
        'https://',
        '',
      ]) {
        expect(LocalFiles.isSafeHttpUrl(bad), isFalse, reason: bad);
        await expectLater(
          LocalFiles.openUrl(bad),
          throwsA(isA<LocalFileFailure>()),
        );
      }
    });
  });

  group('Безопасность: UpdateInstaller (URL и права)', () {
    test('isTrustedDownloadUrl разрешает только HTTPS GitHub', () {
      expect(
        UpdateInstaller.isTrustedDownloadUrl(
          'https://github.com/vyto4ka/vysh/releases/download/v1.0.0/vysh.tar.gz',
        ),
        isTrue,
      );
      expect(
        UpdateInstaller.isTrustedDownloadUrl(
          'https://objects.githubusercontent.com/github-production-release-asset/123',
        ),
        isTrue,
      );
      for (final bad in [
        'http://github.com/vyto4ka/vysh/releases/download/v1.0.0/vysh.tar.gz',
        'https://evil.com/vysh.tar.gz',
        'https://github.com.evil.com/vysh.tar.gz',
        'file:///tmp/vysh.tar.gz',
        '',
      ]) {
        expect(UpdateInstaller.isTrustedDownloadUrl(bad), isFalse, reason: bad);
      }
    });
  });

  group('Безопасность: SSH-баннер и MobaXterm UNC', () {
    test('TerminalSession.sanitizeBanner удаляет ESC/ANSI/OSC и C0/C1', () {
      const raw =
          'Welcome\x1b[2J\x1b]7;file://evil/tmp\x07\nLine 2\tOK\r\nПривет\x7f\x9b31m!';
      final clean = TerminalSession.sanitizeBanner(raw);
      expect(clean, isNot(contains('\x1b')));
      expect(clean, isNot(contains('\x07')));
      expect(clean, isNot(contains('\x7f')));
      expect(clean, isNot(contains('\x9b')));
      expect(clean, contains('Welcome'));
      expect(clean, contains('\nLine 2\tOK\r\nПривет'));
    });

    test('импорт .mxtsessions обнуляет UNC-пути приватного ключа', () {
      const uncIni = '''
[Bookmarks]
SubRep=
ImgNum=42
Server1=#109#0%10.0.0.1%22%root%%-1%-1%%%%%0%0%0%\\\\attacker\\share\\id_rsa%%-1%0%0%0%%1080%%0%0%1#MobaFont%10%0%0%-1%15%236,236,236%30,30,30%180,180,192%0%-1%0%%xterm%-1%0%_Std_Colors_0_%80%24%0%1%-1%<none>%%0%0%-1#0# #-1
''';
      final parsed = parseMxtSessions(uncIni);
      expect(parsed.sshSessions, hasLength(1));
      expect(parsed.sshSessions.single.ssh!.privateKeyPath, isEmpty);
    });
  });

  group('Безопасность: права 0600 на бэкапы и JsonStore (POSIX)', () {
    late Directory tmp;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('vysh-sec-perm-');
      AppPaths.configDirForTest = tmp;
    });

    tearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    test('JsonStore и BackupController выставляют права 0600 на Linux/macOS', () async {
      if (!Platform.isLinux && !Platform.isMacOS) return;

      final store = JsonStore('perm-test.json');
      expect(await store.write({'ok': true}), isTrue);
      final mode = store.file.statSync().mode & 0x1FF;
      expect(mode, 0x180); // 0600

      final docStore = _MemDocStore()
        ..data = [
          const Host(
            id: 'h1',
            label: 'srv',
            address: '10.0.0.1',
            username: 'root',
          ).toJson(),
        ];
      final secrets = _MemSecrets()..values[passwordKey('h1')] = 'top-secret';
      final c = ProviderContainer(
        overrides: [
          secretStoreProvider.overrideWithValue(secrets),
          documentStoreProvider.overrideWith((_, _) => docStore),
        ],
      );
      addTearDown(c.dispose);

      final bak = File('${tmp.path}/sec.vyshbak');
      final count = await c.read(backupControllerProvider).create(bak);
      expect(count, 0);
      expect(bak.readAsStringSync(), isNot(contains('top-secret')));
      expect(bak.statSync().mode & 0x1FF, 0x180); // 0600
    });
  });

  group('Надёжность: FileCopy прогресс, TransferQueue dispose, BinarySocketPeer', () {
    test('FileCopy прогресс монотонно растёт при копировании нескольких файлов', () async {
      final src = _FakeRemoteSftp()
        ..files['/a.bin'] = List<int>.filled(100, 1)
        ..files['/b.bin'] = List<int>.filled(200, 2);
      final dst = _FakeRemoteSftp();
      final reported = <int>[];
      final copier = FileCopy(
        source: src,
        target: dst,
        cancel: CancelToken(),
        progress: reported.add,
        resolve: (_) async => const CopyDecision(CopyChoice.replace),
      );

      await copier.copy(
        const RemoteEntry(name: 'a.bin', path: '/a.bin', isDir: false, size: 100),
        '/dst/a.bin',
      );
      await copier.copy(
        const RemoteEntry(name: 'b.bin', path: '/b.bin', isDir: false, size: 200),
        '/dst/b.bin',
      );

      expect(reported, isNotEmpty);
      for (var i = 1; i < reported.length; i++) {
        expect(
          reported[i],
          greaterThanOrEqualTo(reported[i - 1]),
          reason: 'progress regressed: $reported',
        );
      }
      expect(reported.last, 300);
    });

    test('TransferQueue не падает при завершении задачи после dispose контейнера', () async {
      final c = ProviderContainer();
      final gate = Completer<void>();
      c.read(transferQueueProvider.notifier).enqueue(
            tabId: 't1',
            direction: TransferDirection.download,
            name: 'file.bin',
            localPath: '/tmp/a',
            remotePath: '/a',
            total: 10,
            run: (_, _) => gate.future,
          );
      c.dispose();
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });

    test('BinarySocketPeer корректно закрывается на битом IPC-кадре', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final closed = Completer<void>();

      server.listen((socket) {
        BinarySocketPeer(
          socket,
          onClosed: () {
            if (!closed.isCompleted) closed.complete();
          },
          onRequest: (_, _) async => null,
        );
      });

      final client = await Socket.connect(
        InternetAddress.loopbackIPv4,
        server.port,
      );
      addTearDown(client.destroy);
      // Формируем кадр с валидным заголовком (length=4, kind=1, id=1) и невалидным телом StandardMessageCodec (0xFF).
      final bad = Uint8List(9 + 4);
      final bd = ByteData.sublistView(bad);
      bd.setUint32(0, 4, Endian.big);
      bd.setUint8(4, 1);
      bd.setUint32(5, 1, Endian.big);
      bad[9] = 0xFF;
      client.add(bad);
      await client.flush();

      await closed.future.timeout(const Duration(seconds: 5));
    });
  });
}
