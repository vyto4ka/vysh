import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vysh/app/terminal/session_auth.dart';
import 'package:vysh/infra/platform/android_wakelock.dart';
import 'package:vysh/infra/platform/local_directories.dart';
import 'package:vysh/infra/platform/local_files.dart';
import 'package:vysh/infra/update/update_installer.dart';
import 'package:vysh/infra/update/update_service.dart';
import 'package:vysh/l10n/app_strings.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('iOS хранилища и пути', () {
    test('LocalDirectories.resolve на iOS игнорирует HOME и открывает Documents', () async {
      final root = await Directory.systemTemp.createTemp('vysh-ios-home-');
      try {
        final docs = '${root.path}/Documents';
        final resolved = await LocalDirectories.resolve(
          android: false,
          ios: true,
          candidates: ['/'],
          documents: () async => docs,
        );
        expect(resolved, docs);
        expect(await Directory(docs).exists(), isTrue);
      } finally {
        await root.delete(recursive: true);
      }
    });

    test('defaultDownloadsDirFor на iOS указывает в Documents/Downloads, а не в HOME', () {
      final path = LocalFiles.defaultDownloadsDirFor(
        android: false,
        ios: true,
        linux: false,
        home: '/var/mobile/Containers/Data/Application/UUID-1',
        systemTemp: '/tmp',
        iosDocumentsDir: '/var/mobile/Containers/Data/Application/UUID-1/Documents',
        configDir: '/var/mobile/Containers/Data/Application/UUID-1/Library/Application Support/vysh',
      );
      expect(
        path,
        LocalFiles.join(
          '/var/mobile/Containers/Data/Application/UUID-1/Documents',
          'Downloads',
        ),
      );

      final fallback = LocalFiles.defaultDownloadsDirFor(
        android: false,
        ios: true,
        linux: false,
        home: '/var/mobile/Containers/Data/Application/UUID-1',
        systemTemp: '/tmp',
        iosDocumentsDir: null,
        configDir: '/var/mobile/Containers/Data/Application/UUID-1/Library/Application Support/vysh',
      );
      expect(
        fallback,
        LocalFiles.join(
          '/var/mobile/Containers/Data/Application/UUID-1/Library/Application Support/vysh',
          'Downloads',
        ),
      );
    });

    test('resolveKeyPath поддерживает относительные keys/ и перенос после смены UUID контейнера iOS', () async {
      final root = await Directory.systemTemp.createTemp('vysh-ios-keys-');
      try {
        final configDir = Directory('${root.path}/Library/Application Support/vysh');
        final keyFile = File('${configDir.path}/keys/id_ed25519');
        await keyFile.parent.create(recursive: true);
        await keyFile.writeAsString('dummy-key');

        // Относительный путь от папки профиля переживает любое обновление .ipa.
        expect(
          resolveKeyPath('keys/id_ed25519', configDir: configDir.path),
          LocalFiles.join(configDir.path, 'keys${Platform.pathSeparator}id_ed25519'),
        );

        // Старый абсолютный путь с прежним UUID контейнера iOS резолвится в текущий configDir.
        const oldSupportPath =
            '/var/mobile/Containers/Data/Application/OLD-UUID-1234/Library/Application Support/vysh/keys/id_ed25519';
        expect(
          resolveKeyPath(oldSupportPath, configDir: configDir.path),
          LocalFiles.join(configDir.path, 'keys/id_ed25519'),
        );

        const oldDocsPath =
            '/var/mobile/Containers/Data/Application/OLD-UUID-5678/Documents/vysh/keys/id_ed25519';
        expect(
          resolveKeyPath(oldDocsPath, configDir: configDir.path),
          LocalFiles.join(configDir.path, 'keys/id_ed25519'),
        );
      } finally {
        await root.delete(recursive: true);
      }
    });
  });

  group('iOS фоновые сессии и обновления', () {
    const channel = MethodChannel('uwu.vyto4ka.vysh/wakelock');

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('BackgroundSessions на iOS вызывает acquire и release на канале wakelock', () async {
      final calls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call.method);
            return true;
          });

      const bg = AndroidBackgroundSessions(debugIsIOS: true);
      bg.active('prod');
      bg.idle();
      await Future<void>.delayed(Duration.zero);

      expect(calls, ['acquire', 'release']);
    });

    test('UpdateService находит .ipa и открывает его в браузере', () {
      final assets = [
        {'name': 'vysh-v1.0.0-linux-x64.tar.gz', 'browser_download_url': 'https://example.com/linux.tar.gz'},
        {'name': 'vysh-v1.0.0-ios.ipa', 'browser_download_url': 'https://example.com/vysh-v1.0.0-ios.ipa'},
      ];
      final found = UpdateService.findIpaAsset(assets);
      expect(found?['name'], 'vysh-v1.0.0-ios.ipa');
      expect(UpdateService.isSetupAsset('vysh-v1.0.0-ios.ipa'), isTrue);
      expect(
        UpdateInstaller.extensionFromUrl('https://github.com/vyto4ka/vysh/releases/download/v1.0.0/vysh-v1.0.0-ios.ipa'),
        '.ipa',
      );
    });

    test('Локализация уведомления о загрузках iOS присутствует на обоих языках', () {
      const ru = AppStrings(isRu: true);
      const en = AppStrings(isRu: false);
      expect(ru.downloadingToIosDownloads, contains('Файлы'));
      expect(en.downloadingToIosDownloads, contains('Files'));
    });
  });

  group('iOS конфигурация бандла и file_selector', () {
    test('ios/Runner/Info.plist содержит нужные ключи для Files.app и LAN SSH', () {
      final plist = File('ios/Runner/Info.plist').readAsStringSync();
      expect(plist, contains('<key>UIFileSharingEnabled</key>'));
      expect(plist, contains('<key>LSSupportsOpeningDocumentsInPlace</key>'));
      expect(plist, contains('<key>NSLocalNetworkUsageDescription</key>'));
      expect(plist, contains('<key>ITSAppUsesNonExemptEncryption</key>'));
      expect(plist, contains('<string>vysh</string>'));
    });

    test('Все вызовы XTypeGroup для openFile задают uniformTypeIdentifiers (требование file_selector_ios)', () {
      for (final path in const [
        'lib/ui/settings/backup_section.dart',
        'lib/ui/hosts/mxt_sessions_io.dart',
        'lib/ui/settings/terminal_font_section.dart',
      ]) {
        final content = File(path).readAsStringSync();
        expect(
          content,
          contains('uniformTypeIdentifiers:'),
          reason: '$path должен указывать uniformTypeIdentifiers для file_selector_ios',
        );
      }
    });
  });
}
