import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vysh/app/controllers/hosts_controller.dart';
import 'package:vysh/app/dependencies.dart';
import 'package:vysh/domain/models/host.dart';
import 'package:vysh/domain/ports/document_store.dart';
import 'package:vysh/domain/ports/secret_store.dart';
import 'package:vysh/domain/services/mobaxterm_sessions.dart';
import 'package:vysh/l10n/app_strings.dart';
import 'package:vysh/ui/hosts/hosts_page.dart';
import 'package:vysh/ui/hosts/mxt_sessions_io.dart';

class _MemoryStore implements DocumentStore {
  Object? data;
  int writes = 0;

  @override
  Object? readSync() => data;

  @override
  Future<bool> write(Object? value) async {
    writes++;
    data = value;
    return true;
  }
}

class _FakeSecrets implements SecretStore {
  @override
  Future<String?> read(String key) async => null;

  @override
  Future<void> write(String key, String value) async {}

  @override
  Future<void> delete(String key) async {}
}

void main() {
  group('MobaXterm .mxtsessions: разбор и экспорт', () {
    const sampleMixed =
        '[Bookmarks]\r\n'
        'SubRep=\r\n'
        'ImgNum=42\r\n'
        '192.0.2.42 (admin)=#109#0%192.0.2.42%22%admin%%-1%-1%%%%%0%-1%0%%%-1%-1%0%0%%1080%%0%0%1%%0%%%%0%-1%-1%0%%%0#MobaFont%10%0%0%-1%15%236,236,236%30,30,30%180,180,192%0%-1%0%%xterm%-1%0%_Std_Colors_0_%80%24%0%1%-1%<none>%%0%0%-1%0%#0# #-1\r\n'
        '192.0.2.42 (admin) (1)=#140#7%192.0.2.42%22%admin%-1%0%%0%0%%0%%1080%%%%0#MobaFont%10%0%0%-1%15%236,236,236%30,30,30%180,180,192%0%-1%0%%xterm%-1%0%_Std_Colors_0_%80%24%0%1%-1%<none>%%0%0%-1%0%#0# #-1\r\n'
        '192.0.2.43 (admin)=#109#0%192.0.2.43%2222%admin%%-1%-1%%%%%0%-1%0%%%-1%-1%0%0%%1080%%0%0%1%%0%%%%0%-1%-1%0%%%0#MobaFont%10%0%0%-1%15%236,236,236%30,30,30%180,180,192%0%-1%0%%xterm%-1%0%_Std_Colors_0_%80%24%0%1%-1%<none>%%0%0%-1%0%#0# #-1\r\n'
        '192.0.2.43 (admin) (1)=#109#0%192.0.2.43%2222%admin%%-1%-1%%%%%0%-1%0%%%-1%-1%0%0%%1080%%0%0%1%%0%%%%0%-1%-1%0%%%0#MobaFont%10%0%0%-1%15%236,236,236%30,30,30%180,180,192%0%-1%0%%xterm%-1%0%_Std_Colors_0_%80%24%0%1%-1%<none>%%0%0%-1%0%#0# #-1\r\n'
        'win-rdp=#91#4%192.0.2.99%3389%user%0%0%0%0%-1%0%0%-1%%%%%0%0%%-1%%-1%-1%0%-1%0%-1%0%0%0%0%#MobaFont%10%0%0%-1%15%236,236,236%30,30,30%180,180,192%0%-1%0%%xterm%-1%0%_Std_Colors_0_%80%24%0%1%-1%<none>%%0%0%-1%0%#0# #-1\r\n';

    test('отбирает только SSH (#109#0%), пропуская SFTP (#140#7%) и RDP', () {
      final parsed = parseMxtSessionsBytes(
        Uint8List.fromList(utf8.encode(sampleMixed)),
      );
      expect(parsed.sshSessions, hasLength(3));
      expect(parsed.skippedNonSsh, 2);
      expect(
        parsed.suggestedGroup('MobaXterm_Sessions.mxtsessions'),
        'MobaXterm_Sessions',
      );

      final all = parsed.buildHosts(targetGroup: 'Stage');
      expect(all, hasLength(3));
      expect(all.every((h) => h.group == 'Stage'), isTrue);
      expect(all[0].address, '192.0.2.42');
      expect(all[0].port, 22);
      expect(all[0].username, 'admin');
      expect(all[1].port, 2222);

      final deduped = parsed.buildHosts(
        targetGroup: 'Stage',
        skipDuplicates: true,
      );
      expect(deduped, hasLength(2));
    });

    test('разбирает все поля спецификации SSH, терминала, палитры и цветов вкладок', () {
      final palette16 = List.generate(16, (i) => '$i,$i,$i').join('%');
      final line =
          'env=prod (db)= ; logout #109#'
          '0%[2001:db8::10]%2200%<default>%%0%0%'
          'echo __DBLQUO__hi__DBLQUO____PTVIRG__ ls __PIPE__ head%'
          'gw1.example__PIPE__gw2.example%22__PIPE__2222%u1__PIPE__u2%'
          '-1%0%0%_CurrentDrive_:\\Keys\\id_ed25519%'
          '_ProfileDir_\\.ssh\\gw_key%-1%-1%0%7%proxy.example%22%puser%'
          '-1%-1%2%nc __PERCENT__host __PERCENT__port __PIPE____PIPE__ cat%'
          '1%ecdh%ed25519%chacha20%-1%0%0%-1%'
          '_CurrentDrive_:\\Keys\\cert.pub%_CurrentDrive_:\\Keys\\host_cert.pub%-1%'
          '#JetBrains Mono%12%-1%0%0%15%240,240,240%20,20,20%200,200,200%3%0%-1%'
          '_CurrentDrive_:\\Logs%xterm-256color%0%0%$palette16%120%40%-1%2%0%'
          '<none>%%3%204%-1%-1%10011111111100000000001,x2,0,[],{},,,F5,F6,ESC,2,50000'
          '#2#Primary __DIEZE__1#16711680';

      final parsed = parseMxtSessions(line);
      expect(parsed.sshSessions, hasLength(1));
      final rec = parsed.sshSessions.single;
      expect(rec.name, 'env=prod (db)');
      expect(rec.displayReconnectMessage, isFalse);
      expect(rec.iconNum, 109);
      expect(rec.startMode, MxtStartMode.maximizedDetachedTab);
      expect(rec.comment, 'Primary #1');
      // 16711680 = 0xFF0000 в COLORREF (0x00BBGGRR) -> чистый синий 0xFF0000FF в ARGB
      expect(rec.customTabColor, 0xFF0000FF);

      final ssh = rec.ssh!;
      expect(ssh.remoteHost, '2001:db8::10');
      expect(ssh.port, 2200);
      expect(ssh.username, '');
      expect(ssh.x11Forwarding, isFalse);
      expect(ssh.compression, isFalse);
      expect(ssh.executeCommand, 'echo "hi"; ls | head');
      expect(ssh.gatewayHosts, ['gw1.example', 'gw2.example']);
      expect(ssh.gatewayPorts, [22, 2222]);
      expect(ssh.gatewayUsers, ['u1', 'u2']);
      expect(ssh.stayConnectedAfterCmd, isTrue);
      expect(ssh.privateKeyPath, r'C:\Keys\id_ed25519');
      expect(ssh.gatewayPrivateKeys, ['~/.ssh/gw_key']);
      expect(ssh.proxyType, 7);
      expect(ssh.proxyCommand, 'nc %host %port || cat');
      expect(ssh.sshProtocolVersion, 1);
      expect(ssh.allowAgentForwarding, isTrue);
      expect(ssh.certificatePath, r'C:\Keys\cert.pub');
      expect(ssh.chokesOnFullKexInit, isTrue);

      final term = rec.terminal;
      expect(term.fontName, 'JetBrains Mono');
      expect(term.fontSize, 12);
      expect(term.fontBold, isTrue);
      expect(term.customPalette, hasLength(16));
      expect(term.columns, 120);
      expect(term.rows, 40);
      expect(term.forceFixedSize, isTrue);
      expect(term.syntaxHighlighting, 2);
      expect(term.fontCharset, 204);
      expect(term.expert, isNotNull);
      expect(term.expert!.autoCopySelection, isFalse);
      expect(term.expert!.reconnectKey, 'F5');
      expect(term.expert!.scrollbackLines, 50000);
      expect(term.expert!.featureEnabled(0), isTrue);
      expect(term.expert!.featureEnabled(1), isFalse);

      final host = rec.toHost(group: 'Core');
      expect(host.address, '2001:db8::10');
      expect(host.port, 2200);
      expect(host.username, 'root');
      expect(host.auth, AuthMethod.key);
      expect(host.keyPath, r'C:\Keys\id_ed25519');
      expect(host.color, 0xFF0000FF);
      expect(host.group, 'Core');
    });

    test(
      'цвета вкладки: -1 и clNone (536870911) дают дефолт, RGB <-> BGR совпадает',
      () {
        expect(decodeMxtTabColor('-1'), isNull);
        expect(decodeMxtTabColor('536870911'), isNull);
        expect(decodeMxtTabColor('255'), 0xFFFF0000); // red
        expect(decodeMxtTabColor('65280'), 0xFF00FF00); // green
        expect(decodeMxtTabColor('16711680'), 0xFF0000FF); // blue

        expect(encodeMxtTabColor(0xFF6750A4), '-1');
        expect(decodeMxtTabColor(encodeMxtTabColor(0xFF0061A4)), 0xFF0061A4);
      },
    );

    test(
      'кодировки Windows-1251 (кириллица), Windows-1252 (€) и UTF-16LE BOM',
      () {
        // «Группа» в CP1251: Г(C3) р(F0) у(F3) п(EF) п(EF) а(E0)
        // «Узел» в CP1251: У(D3) з(E7) е(E5) л(EB)
        final headerAscii = '[Bookmarks]\r\nSubRep='.codeUnits;
        const groupCp1251 = [0xC3, 0xF0, 0xF3, 0xEF, 0xEF, 0xE0];
        final midAscii = '\r\nImgNum=41\r\n'.codeUnits;
        const nameCp1251 = [0xD3, 0xE7, 0xE5, 0xEB];
        final restAscii =
            '=#109#0%192.0.2.10%22%deploy%%-1%-1%%%%%0%-1%0%%%-1%-1%0%0%%1080%%0%0%1%%0%%%%0%-1%-1%0%%%0#MobaFont%10%0%0%-1%15%236,236,236%30,30,30%180,180,192%0%-1%0%%xterm%-1%0%_Std_Colors_0_%80%24%0%1%-1%<none>%%0%0%-1%0%#0# #-1\r\n'
                .codeUnits;

        final cp1251Bytes = Uint8List.fromList([
          ...headerAscii,
          ...groupCp1251,
          ...midAscii,
          ...nameCp1251,
          ...restAscii,
        ]);
        final parsedRu = parseMxtSessionsBytes(cp1251Bytes);
        expect(parsedRu.suggestedGroup('export.mxtsessions'), 'Группа');
        expect(parsedRu.sshSessions.single.name, 'Узел');

        // Windows-1252: 0x80 = '€'
        final cp1252Bytes = Uint8List.fromList([
          ...'[Bookmarks]\r\nSubRep=EU\r\nImgNum=41\r\n billing '.codeUnits,
          0x80,
          ...restAscii,
        ]);
        final parsedEu = parseMxtSessionsBytes(cp1252Bytes);
        expect(parsedEu.sshSessions.single.name, 'billing €');

        // UTF-16LE с BOM (PowerShell Out-File)
        const utf16Content =
            '[Bookmarks]\r\nSubRep=PS\r\nImgNum=41\r\n'
            'ps-node=#109#0%192.0.2.77%22%admin%#MobaFont#0# #-1\r\n';
        final utf16Bytes = BytesBuilder()..add([0xFF, 0xFE]);
        for (final unit in utf16Content.codeUnits) {
          utf16Bytes.add([unit & 0xFF, (unit >> 8) & 0xFF]);
        }
        final parsedUtf16 = parseMxtSessionsBytes(utf16Bytes.toBytes());
        expect(parsedUtf16.suggestedGroup('ps.mxtsessions'), 'PS');
        expect(parsedUtf16.sshSessions.single.ssh!.remoteHost, '192.0.2.77');
      },
    );

    test(
      'игнорирует посторонние секции MobaXterm.ini и поддерживает подпапки',
      () {
        const ini =
            '[Misc]\r\n'
            'PassKey=something\r\n'
            '[Bookmarks]\r\n'
            'SubRep=\r\n'
            'ImgNum=42\r\n'
            '[Bookmarks_1]\r\n'
            'SubRep=Infra\\Database\r\n'
            'ImgNum=41\r\n'
            'pg-1=#109#0%192.0.2.50%22%postgres%#MobaFont#0# #-1\r\n'
            '[Bookmarks_2]\r\n'
            'SubRep=Infra\\Cache\r\n'
            'ImgNum=41\r\n'
            'redis-1=#109#0%192.0.2.51%22%redis%#MobaFont#0# #-1\r\n';

        final parsed = parseMxtSessions(ini);
        expect(parsed.sshSessions, hasLength(2));
        expect(parsed.distinctSubfolders, ['Infra/Database', 'Infra/Cache']);

        final flat = parsed.buildHosts(targetGroup: 'Imported');
        expect(flat.map((h) => h.group).toList(), ['Imported', 'Imported']);

        final nested = parsed.buildHosts(
          targetGroup: 'Infra',
          preserveSubfolders: true,
        );
        expect(nested.map((h) => h.group).toList(), [
          'Infra/Database',
          'Infra/Cache',
        ]);
      },
    );

    test(
      'экспорт группы даёт каноничную строку MobaXterm и проходит round-trip',
      () {
        const hosts = [
          Host(
            id: 'h1',
            label: '192.0.2.42 (admin)',
            address: '192.0.2.42',
            port: 22,
            username: 'admin',
            group: 'Продакшн',
          ),
          Host(
            id: 'h2',
            label: '192.0.2.42 (admin)',
            address: '192.0.2.43',
            port: 2222,
            username: 'deploy',
            auth: AuthMethod.key,
            keyPath: r'C:\Users\deploy\.ssh\id_ed25519',
            group: 'Продакшн',
            color: 0xFF0061A4,
          ),
        ];

        final exported = encodeMxtGroup('Продакшн', hosts);
        expect(
          exported,
          startsWith('[Bookmarks]\r\nSubRep=Продакшн\r\nImgNum=41\r\n'),
        );
        expect(
          exported,
          contains(
            '192.0.2.42 (admin)=#109#0%192.0.2.42%22%admin%%-1%-1%%%%%0%-1%0%%%-1%-1%0%0%%1080%%0%0%1%%0%%%%0%-1%-1%0%%%0#MobaFont%10%0%0%-1%15%236,236,236%30,30,30%180,180,192%0%-1%0%%xterm%-1%0%_Std_Colors_0_%80%24%0%1%-1%<none>%%0%0%-1%0%#0# #-1\r\n',
          ),
        );
        // Повторяющееся название хоста в одной секции получает суффикс (1).
        expect(exported, contains('192.0.2.42 (admin) (1)=#109#'));

        final bytes = encodeMxtGroupBytes('Продакшн', hosts);
        final reparsed = parseMxtSessionsBytes(bytes);
        final group = reparsed.suggestedGroup('ignored.mxtsessions');
        expect(group, 'Продакшн');

        final restored = reparsed.buildHosts(targetGroup: group);
        expect(restored, hasLength(2));
        expect(restored[0].address, '192.0.2.42');
        expect(restored[0].username, 'admin');
        expect(restored[0].auth, AuthMethod.password);
        expect(restored[0].color, 0xFF6750A4);
        expect(restored[0].group, 'Продакшн');

        expect(restored[1].address, '192.0.2.43');
        expect(restored[1].port, 2222);
        expect(restored[1].username, 'deploy');
        expect(restored[1].auth, AuthMethod.key);
        expect(restored[1].keyPath, r'C:\Users\deploy\.ssh\id_ed25519');
        expect(restored[1].color, 0xFF0061A4);
        expect(restored[1].group, 'Продакшн');
      },
    );

    test('ошибки разбора: бинарные данные и файл только с SFTP-закладками', () {
      expect(
        () =>
            parseMxtSessionsBytes(Uint8List.fromList([0x89, 0x50, 0x00, 0x0A])),
        throwsA(
          isA<MxtImportException>().having(
            (e) => e.error,
            'error',
            MxtImportError.invalidFormat,
          ),
        ),
      );

      const sftpOnly =
          '[Bookmarks]\r\nSubRep=\r\nImgNum=42\r\n'
          'files=#140#7%192.0.2.10%22%admin%-1%0%%0%0%%0%%1080%%%%0#MobaFont#0# #-1\r\n';
      expect(
        () => parseMxtSessions(sftpOnly),
        throwsA(
          isA<MxtImportException>()
              .having((e) => e.error, 'error', MxtImportError.noSshSessions)
              .having((e) => e.skippedNonSsh, 'skippedNonSsh', 1),
        ),
      );
    });
  });

  group('UI и HostsController: импорт в группу и действия группы', () {
    test('HostsController.addMany сохраняет пачку хостов за одну запись', () {
      final store = _MemoryStore();
      final container = ProviderContainer(
        overrides: [
          secretStoreProvider.overrideWithValue(_FakeSecrets()),
          documentStoreProvider.overrideWith((ref, _) => store),
        ],
      );
      addTearDown(container.dispose);

      container.read(hostsProvider.notifier).addMany(const [
        Host(id: 'a', label: 'n1', address: '192.0.2.1', group: 'Cluster'),
        Host(id: 'b', label: 'n2', address: '192.0.2.2', group: 'Cluster'),
      ]);

      expect(container.read(hostsProvider), hasLength(2));
      expect(container.read(hostGroupsProvider), ['Cluster']);
      expect(store.writes, 1);
    });

    testWidgets(
      'диалог импорта выбирает группу по чипу и фильтрует дубликаты',
      (tester) async {
        const mxt =
            '[Bookmarks]\r\nSubRep=\r\nImgNum=42\r\n'
            'node-1=#109#0%192.0.2.1%22%admin%#MobaFont#0# #-1\r\n'
            'node-1 (1)=#109#0%192.0.2.1%22%admin%#MobaFont#0# #-1\r\n'
            'node-2=#109#0%192.0.2.2%22%admin%#MobaFont#0# #-1\r\n'
            'sftp-1=#140#7%192.0.2.1%22%admin%#MobaFont#0# #-1\r\n';
        final parsed = parseMxtSessions(mxt);
        ({List<Host> hosts, String group})? result;

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Builder(
                builder: (context) => Scaffold(
                  body: Center(
                    child: FilledButton(
                      onPressed: () async {
                        result = await showMxtImportDialog(
                          context,
                          parsed: parsed,
                          fileName: 'MobaXterm_Sessions.mxtsessions',
                          existingHosts: const [],
                          existingGroups: const ['Продакшн', 'Тест'],
                          strings: const AppStrings(isRu: true),
                        );
                      },
                      child: const Text('open'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();

        expect(
          find.text('Найдено SSH-хостов: 3 (пропущено других сессий: 1)'),
          findsOneWidget,
        );
        expect(find.text('Импортировать (3)'), findsOneWidget);

        // Переключаем группу кликом по чипу существующей группы.
        await tester.tap(find.widgetWithText(ChoiceChip, 'Продакшн'));
        await tester.pumpAndSettle();

        // Включаем фильтр дубликатов user@host:port.
        await tester.tap(find.text('Пропускать совпадения user@host:port (1)'));
        await tester.pumpAndSettle();
        expect(find.text('Импортировать (2)'), findsOneWidget);

        await tester.tap(find.text('Импортировать (2)'));
        await tester.pumpAndSettle();

        expect(result, isNotNull);
        expect(result!.group, 'Продакшн');
        expect(result!.hosts, hasLength(2));
        expect(result!.hosts.every((h) => h.group == 'Продакшн'), isTrue);
      },
    );

    testWidgets(
      'HostsPage показывает кнопки импорта и пункты экспорта группы',
      (tester) async {
        final hostsStore = _MemoryStore();
        final settingsStore = _MemoryStore()..data = {'pingHosts': false};
        final container = ProviderContainer(
          overrides: [
            secretStoreProvider.overrideWithValue(_FakeSecrets()),
            documentStoreProvider.overrideWith(
              (ref, name) =>
                  name == 'settings.json' ? settingsStore : hostsStore,
            ),
          ],
        );
        addTearDown(container.dispose);

        await tester.binding.setSurfaceSize(const Size(1024, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: const MaterialApp(home: Scaffold(body: HostsPage())),
          ),
        );
        await tester.pumpAndSettle();

        // На пустом экране есть и кнопка в шапке, и кнопка в пустом состоянии.
        expect(find.byKey(const ValueKey('import-mxt')), findsOneWidget);
        expect(find.byKey(const ValueKey('empty-import-mxt')), findsOneWidget);

        // Добавляем группу и проверяем меню действий с группой.
        container.read(hostsProvider.notifier).addMany(const [
          Host(
            id: 'h1',
            label: 'srv-1',
            address: '192.0.2.10',
            group: 'Cluster',
          ),
        ]);
        await tester.pumpAndSettle();

        await tester.tap(find.byTooltip('Group actions').first);
        await tester.pumpAndSettle();

        expect(find.text('Import into group…'), findsOneWidget);
        expect(find.text('Export to .mxtsessions…'), findsOneWidget);
      },
    );
  });
}
