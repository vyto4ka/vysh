import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vysh/app/controllers/update_controller.dart';
import 'package:vysh/app/dependencies.dart';
import 'package:vysh/app/settings/app_settings.dart';
import 'package:vysh/app/settings/window_chrome.dart';
import 'package:vysh/domain/ports/document_store.dart';
import 'package:vysh/domain/ports/secret_store.dart';
import 'package:vysh/infra/platform/desktop_env.dart';
import 'package:vysh/infra/platform/window_placement.dart';
import 'package:vysh/infra/update/update_service.dart';
import 'package:vysh/ui/dialogs/update_dialog.dart';
import 'package:vysh/ui/hosts/host_editor.dart';
import 'package:vysh/ui/motion/layered_switcher.dart';
import 'package:vysh/ui/shell/ui_state.dart';
import 'package:vysh/ui/vysh_app.dart';
import 'package:vysh/ui/widgets/memory_lifecycle_host.dart';

class _MemoryStore implements DocumentStore {
  _MemoryStore([this.data]);
  Object? data;
  @override
  Object? readSync() => data;
  @override
  Future<bool> write(Object? data) async {
    this.data = data;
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
  group('DesktopEnv.isTilingFor', () {
    test('распознаёт Hyprland, Sway и Niri по переменным сокетов', () {
      expect(
        DesktopEnv.isTilingFor({
          'HYPRLAND_INSTANCE_SIGNATURE': 'abc',
        }, isLinux: true),
        isTrue,
      );
      expect(
        DesktopEnv.isTilingFor({
          'SWAYSOCK': '/run/user/1000/sway',
        }, isLinux: true),
        isTrue,
      );
      expect(
        DesktopEnv.isTilingFor({
          'NIRI_SOCKET': '/run/user/1000/niri',
        }, isLinux: true),
        isTrue,
      );
    });

    test(
      'распознаёт тайлинговый WM по XDG_CURRENT_DESKTOP и не срабатывает на GNOME/KDE',
      () {
        expect(
          DesktopEnv.isTilingFor({
            'XDG_CURRENT_DESKTOP': 'Hyprland',
          }, isLinux: true),
          isTrue,
        );
        expect(
          DesktopEnv.isTilingFor({
            'XDG_CURRENT_DESKTOP': 'river',
          }, isLinux: true),
          isTrue,
        );
        expect(
          DesktopEnv.isTilingFor({
            'XDG_CURRENT_DESKTOP': 'GNOME',
          }, isLinux: true),
          isFalse,
        );
        expect(
          DesktopEnv.isTilingFor({'XDG_CURRENT_DESKTOP': 'KDE'}, isLinux: true),
          isFalse,
        );
        expect(
          DesktopEnv.isTilingFor({
            'HYPRLAND_INSTANCE_SIGNATURE': 'abc',
          }, isLinux: false),
          isFalse,
        );
      },
    );
  });

  group('hideNativeTitleBarFor', () {
    test(
      'скрывает нативный заголовок на Wayland в тайлинговых WM во всех режимах',
      () {
        for (final mode in TitleBarMode.values) {
          expect(
            hideNativeTitleBarFor(
              mode,
              customTitleBar: mode == TitleBarMode.custom,
              isWayland: true,
              isTiling: true,
            ),
            isTrue,
          );
        }
      },
    );

    test('на X11 в тайлинговых WM и в обычных DE следует customTitleBar', () {
      expect(
        hideNativeTitleBarFor(
          TitleBarMode.auto,
          customTitleBar: false,
          isWayland: false,
          isTiling: true,
        ),
        isFalse,
      );
      expect(
        hideNativeTitleBarFor(
          TitleBarMode.system,
          customTitleBar: false,
          isWayland: true,
          isTiling: false,
        ),
        isFalse,
      );
      expect(
        hideNativeTitleBarFor(
          TitleBarMode.custom,
          customTitleBar: true,
          isWayland: true,
          isTiling: false,
        ),
        isTrue,
      );
    });
  });

  group('WindowPlacement.fitBoundsToDisplays', () {
    test(
      '1080p при 150% DPI (1280×672): высота сжимается и заголовок не уходит в минус',
      () {
        final rect = WindowPlacement.fitBoundsToDisplays(
          workAreas: const [Rect.fromLTWH(0, 0, 1280, 672)],
        );
        expect(rect.width, 1200);
        expect(rect.height, 672);
        expect(rect.left, 40);
        expect(rect.top, 0);
      },
    );

    test('частично уехавшее за край окно возвращается в рабочую область', () {
      final rect = WindowPlacement.fitBoundsToDisplays(
        saved: const Rect.fromLTWH(1750, -30, 1200, 760),
        workAreas: const [Rect.fromLTWH(0, 0, 1920, 1040)],
      );
      expect(rect, const Rect.fromLTWH(720, 0, 1200, 760));
    });

    test(
      'отключённый второй монитор: окно центрируется на экране под курсором',
      () {
        final rect = WindowPlacement.fitBoundsToDisplays(
          saved: const Rect.fromLTWH(2500, 80, 1200, 760),
          workAreas: const [
            Rect.fromLTWH(0, 0, 1920, 1040),
            Rect.fromLTWH(-1920, 0, 1920, 1040),
          ],
          cursor: const Offset(-800, 400),
        );
        expect(rect, const Rect.fromLTWH(-1560, 140, 1200, 760));
      },
    );
  });

  group('Перетаскивание окна поверх модальных диалогов', () {
    testWidgets(
      'при открытом окне обновления перетаскивание работает и за верхнюю полосу, и за фон, и за шапку диалога',
      (tester) async {
        tester.view.physicalSize = const Size(1000, 700);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        final calls = <String>[];
        const channel = MethodChannel('window_manager');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              calls.add(call.method);
              if (call.method == 'isMaximized') return false;
              return true;
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null),
        );

        final stores = <String, _MemoryStore>{
          'settings.json': _MemoryStore(
            const AppSettings(
              language: AppLanguage.ru,
              titleBarMode: TitleBarMode.custom,
              checkForUpdates: false,
            ).toJson(),
          ),
        };

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              customTitleBarProvider.overrideWithValue(true),
              secretStoreProvider.overrideWithValue(_FakeSecrets()),
              documentStoreProvider.overrideWith(
                (ref, name) => stores.putIfAbsent(name, _MemoryStore.new),
              ),
              updateInfoProvider.overrideWith((_) async => null),
            ],
            child: const VyshApp(),
          ),
        );
        await tester.pumpAndSettle();

        const info = UpdateInfo(
          currentVersion: '0.7.10',
          latestVersion: 'v0.7.11',
          downloadUrl: 'https://example.com/vysh-windows-x64.zip',
          releaseUrl: 'https://example.com/releases/tag/v0.7.11',
          releaseNotes:
              '| Платформа | Файлы и пакеты |\n'
              '| :--- | :--- |\n'
              '| **Windows** | vysh-v0.7.11-windows-x64.zip |\n\n'
              '### ✨ Новое\n'
              '- Кнопка отключения\n\n'
              '**Все изменения:** [v0.7.10…v0.7.11](https://github.com/vyto4ka/vysh/compare/v0.7.10...v0.7.11)',
          assetSize: 1024 * 1024,
          openInBrowser: false,
        );
        UpdateService.fetchUpdate = () async => info;
        addTearDown(UpdateService.resetAutoCheck);

        showUpdateDialog(rootNavigatorKey.currentContext!, info);
        await tester.pumpAndSettle();

        // Плашка с версиями/сборками и подвал сравнения версий скрыты.
        expect(find.textContaining('Файлы и пакеты'), findsNothing);
        expect(find.textContaining('Все изменения'), findsNothing);
        expect(find.textContaining('Кнопка отключения'), findsOneWidget);

        calls.clear();
        // 1. Перетаскивание за верхнюю полосу окна поверх модального барьера.
        await tester.dragFrom(const Offset(200, 18), const Offset(40, 20));
        await tester.pump();
        expect(calls, contains('startDragging'));

        calls.clear();
        // 2. Перетаскивание за затемнённый фон вокруг диалога обновления.
        await tester.dragFrom(const Offset(60, 350), const Offset(40, 20));
        await tester.pump();
        expect(calls, contains('startDragging'));

        calls.clear();
        // 3. Перетаскивание за заголовок самого окна обновления.
        await tester.drag(
          find.text('Доступно обновление'),
          const Offset(30, 15),
        );
        await tester.pump();
        expect(calls, contains('startDragging'));

        await tester.tap(find.text('Позже'));
        await tester.pumpAndSettle();

        // 4. При открытой боковой шторке редактора хоста верхняя полоса тоже активна.
        showHostEditor(rootNavigatorKey.currentContext!);
        await tester.pumpAndSettle();
        calls.clear();
        await tester.dragFrom(const Offset(180, 18), const Offset(40, 15));
        await tester.pump(const Duration(milliseconds: 350));
        expect(calls, contains('startDragging'));
      },
    );
  });

  group('Закрытие всплывающих подсказок на ПК', () {
    testWidgets(
      'подсказка скрывается при переключении вкладки LayeredSwitcher и при потере фокуса окна',
      (tester) async {
        const channel = MethodChannel('window_manager');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async => true);
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null),
        );

        var activeIndex = 0;
        late StateSetter setTab;
        await tester.pumpWidget(
          MaterialApp(
            home: MemoryLifecycleHost(
              child: StatefulBuilder(
                builder: (context, setState) {
                  setTab = setState;
                  return Scaffold(
                    body: LayeredSwitcher(
                      index: activeIndex,
                      children: [
                        Center(
                          child: Tooltip(
                            message: 'Подсказка первой вкладки',
                            waitDuration: Duration.zero,
                            child: const SizedBox(width: 80, height: 40),
                          ),
                        ),
                        const Center(child: Text('Вторая вкладка')),
                      ],
                    ),
                  );
                },
              ),
            ),
          ),
        );

        final gesture = await tester.createGesture(
          kind: PointerDeviceKind.mouse,
        );
        addTearDown(gesture.removePointer);
        await gesture.addPointer(location: Offset.zero);
        await gesture.moveTo(const Offset(400, 300));
        await tester.pumpAndSettle();
        expect(find.text('Подсказка первой вкладки'), findsOneWidget);

        // Переключение вкладки сразу убирает оверлей подсказки, несмотря на pauseHidden.
        setTab(() => activeIndex = 1);
        await tester.pumpAndSettle();
        expect(find.text('Подсказка первой вкладки'), findsNothing);

        // Возвращаемся и проверяем сброс при blur окна.
        setTab(() => activeIndex = 0);
        await tester.pumpAndSettle();
        await gesture.moveTo(const Offset(10, 10));
        await tester.pump();
        await gesture.moveTo(const Offset(400, 300));
        await tester.pumpAndSettle();
        expect(find.text('Подсказка первой вкладки'), findsOneWidget);

        await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .handlePlatformMessage(
              'window_manager',
              const StandardMethodCodec().encodeMethodCall(
                const MethodCall('onEvent', {'eventName': 'blur'}),
              ),
              (_) {},
            );
        await tester.pumpAndSettle();
        expect(find.text('Подсказка первой вкладки'), findsNothing);
      },
    );
  });
}
