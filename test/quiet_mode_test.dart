import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vysh/app/controllers/fonts_controller.dart';
import 'package:vysh/app/controllers/hosts_controller.dart';
import 'package:vysh/app/controllers/settings_controller.dart';
import 'package:vysh/app/controllers/update_controller.dart';
import 'package:vysh/app/dependencies.dart';
import 'package:vysh/app/settings/app_settings.dart';
import 'package:vysh/domain/models/host.dart';
import 'package:vysh/domain/ports/document_store.dart';
import 'package:vysh/domain/ports/secret_store.dart';
import 'package:vysh/infra/update/update_service.dart';
import 'package:vysh/ui/hosts/host_card.dart';
import 'package:vysh/ui/settings/settings_page.dart';
import 'package:vysh/ui/settings/update_section.dart';
import 'package:vysh/ui/shell/home_switcher.dart';

class _MemoryStore implements DocumentStore {
  _MemoryStore([this.data]);
  Object? data;

  @override
  Object? readSync() => data;

  @override
  Future<bool> write(Object? value) async {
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
  final defaultFetch = UpdateService.fetchUpdate;
  final defaultStateStore = UpdateService.stateStore;

  tearDown(() {
    UpdateService.resetAutoCheck();
    UpdateService.fetchUpdate = defaultFetch;
    UpdateService.stateStore = defaultStateStore;
  });

  test(
    'AppSettings по умолчанию в тихом режиме и корректно вычисляет эффективные флаги сети',
    () {
      const base = AppSettings(pingHosts: true, checkForUpdates: true);
      expect(base.quietMode, isTrue);
      expect(base.effectivePingHosts, isFalse);
      expect(base.effectiveCheckForUpdates, isFalse);

      final active = base.copyWith(quietMode: false);
      expect(active.quietMode, isFalse);
      expect(active.pingHosts, isTrue);
      expect(active.checkForUpdates, isTrue);
      expect(active.effectivePingHosts, isTrue);
      expect(active.effectiveCheckForUpdates, isTrue);

      final restored = AppSettings.fromJson(active.toJson());
      expect(restored.quietMode, isFalse);
      expect(restored.pingHosts, isTrue);
      expect(restored.checkForUpdates, isTrue);

      // При отсутствии ключа в JSON по умолчанию включается тихий режим.
      expect(AppSettings.fromJson(const {}).quietMode, isTrue);
    },
  );

  test(
    'в тихом режиме updateInfoProvider и reachabilityProvider не делают сетевых запросов',
    () async {
      UpdateService.resetAutoCheck();
      var fetchCalls = 0;
      UpdateService.fetchUpdate = () async {
        fetchCalls++;
        return const UpdateInfo(
          currentVersion: '0.8.0',
          latestVersion: 'v9.9.9',
          downloadUrl: 'https://example.invalid/vysh.zip',
          releaseUrl: 'https://example.invalid/release',
          assetSize: 1024,
          openInBrowser: false,
        );
      };

      final settingsStore = _MemoryStore({
        'pingHosts': true,
        'checkForUpdates': true,
      });
      final otherStore = _MemoryStore();
      UpdateService.stateStore = () => otherStore;

      final container = ProviderContainer(
        overrides: [
          secretStoreProvider.overrideWithValue(_FakeSecrets()),
          documentStoreProvider.overrideWith(
            (ref, name) => name == 'settings.json' ? settingsStore : otherStore,
          ),
        ],
      );
      addTearDown(container.dispose);

      final update = await container.read(updateInfoProvider.future);
      expect(update, isNull);
      expect(fetchCalls, 0);

      // Неразрешимый домен вернул бы ошибку DNS, если бы провайдер пошёл в сеть.
      final ping = await container.read(
        reachabilityProvider(('offline.invalid', 22)).future,
      );
      expect(ping, (ms: null, error: null));
    },
  );

  testWidgets(
    'верхний переключатель по умолчанию выключен (тихий режим), а при активации открывает Обновления и пинг',
    (tester) async {
      final settingsStore = _MemoryStore({
        'pingHosts': true,
        'checkForUpdates': false,
      });
      final otherStore = _MemoryStore();

      final container = ProviderContainer(
        overrides: [
          secretStoreProvider.overrideWithValue(_FakeSecrets()),
          documentStoreProvider.overrideWith(
            (ref, name) => name == 'settings.json' ? settingsStore : otherStore,
          ),
          systemFontsProvider.overrideWith((ref) async => const []),
          updateInfoProvider.overrideWith((_) async => null),
        ],
      );
      addTearDown(container.dispose);

      await tester.binding.setSurfaceSize(const Size(960, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: Scaffold(body: SettingsPage())),
        ),
      );
      await tester.pumpAndSettle();

      final quietFinder = find.byKey(const ValueKey('quiet-mode-switch'));
      expect(quietFinder, findsOneWidget);

      // По умолчанию переключатель выключен — тихий режим активен.
      final initialSwitch = tester.widget<SwitchListTile>(quietFinder);
      expect(initialSwitch.value, isFalse);
      expect(find.byType(UpdateSection), findsNothing);
      expect(find.text('Updates'), findsNothing);
      expect(find.text('Enable "Background network" above'), findsOneWidget);

      // Карточка расположена строго выше первого раздела («Appearance»).
      final quietTop = tester.getTopLeft(quietFinder).dy;
      final appearanceTop = tester.getTopLeft(find.text('Appearance')).dy;
      expect(quietTop, lessThan(appearanceTop));

      final initialPingTile = tester.widget<SwitchListTile>(
        find.widgetWithText(SwitchListTile, 'Check reachability'),
      );
      expect(initialPingTile.value, isFalse);
      expect(initialPingTile.onChanged, isNull);

      // Активируем верхнюю плашку — развязываем руки приложению.
      await tester.tap(quietFinder);
      await tester.pumpAndSettle();

      expect(find.byType(UpdateSection), findsOneWidget);
      final enabledPingTile = tester.widget<SwitchListTile>(
        find.widgetWithText(SwitchListTile, 'Check reachability'),
      );
      expect(enabledPingTile.value, isTrue);
      expect(enabledPingTile.onChanged, isNotNull);

      final saved = settingsStore.data as Map<String, Object?>;
      expect(saved['quietMode'], isFalse);
      expect(saved['pingHosts'], isTrue);

      // Выключаем обратно — возвращается тихий режим.
      await tester.tap(quietFinder);
      await tester.pumpAndSettle();

      expect(find.byType(UpdateSection), findsNothing);
      expect((settingsStore.data as Map<String, Object?>)['quietMode'], isTrue);
    },
  );

  testWidgets(
    'в тихом режиме скрыта точка обновления на вкладке Настройки и бейдж пинга на HostCard',
    (tester) async {
      const fakeUpdate = UpdateInfo(
        currentVersion: '0.8.0',
        latestVersion: 'v0.9.0',
        downloadUrl: 'https://example.invalid/vysh.zip',
        releaseUrl: 'https://example.invalid/release',
        assetSize: 1024,
        openInBrowser: false,
      );
      final settingsStore = _MemoryStore({
        'quietMode': false,
        'pingHosts': true,
      });
      final container = ProviderContainer(
        overrides: [
          secretStoreProvider.overrideWithValue(_FakeSecrets()),
          documentStoreProvider.overrideWith(
            (ref, name) =>
                name == 'settings.json' ? settingsStore : _MemoryStore(),
          ),
          updateInfoProvider.overrideWith((ref) async {
            if (!ref.watch(settingsProvider.select((s) => !s.quietMode))) {
              return null;
            }
            return fakeUpdate;
          }),
          reachabilityProvider.overrideWith(
            (ref, _) async => (ms: 12, error: null),
          ),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  HomeTabs(),
                  HostCard(
                    host: Host(id: 'h1', label: 'Node', address: '192.0.2.1'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('dot')), findsOneWidget);
      expect(find.text('12ms'), findsOneWidget);

      container.read(settingsProvider.notifier).setQuietMode(true);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('dot')), findsNothing);
      expect(find.text('12ms'), findsNothing);
    },
  );
}
