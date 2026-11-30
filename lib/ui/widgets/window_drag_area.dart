import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:window_manager/window_manager.dart';

import '../../app/settings/app_settings.dart';
import '../../app/settings/window_chrome.dart';
import '../../infra/platform/capabilities.dart';
import '../shell/ui_state.dart';
import '../shell/window_buttons.dart';

/// Следит за маршрутами поверх главного экрана [AppShell], чтобы при открытых
/// диалогах, боковых шторках и полноэкранных страницах окно со своим
/// заголовком сохраняло зону перетаскивания и кнопки управления окном.
class ModalWindowChromeObserver extends NavigatorObserver {
  final List<Route<dynamic>> _routes = [];
  bool _disposed = false;

  final state = ValueNotifier<({bool hasOverlay, bool isPage})>((
    hasOverlay: false,
    isPage: false,
  ));

  void dispose() {
    _disposed = true;
    state.dispose();
  }

  void _sync() {
    if (_disposed) return;
    final hasOverlay = _routes.any((r) => !r.isFirst);
    final isPage =
        _routes.isNotEmpty &&
        !_routes.last.isFirst &&
        _routes.last is PageRoute;
    final next = (hasOverlay: hasOverlay, isPage: isPage);
    if (state.value == next) return;
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.persistentCallbacks ||
        phase == SchedulerPhase.midFrameMicrotasks) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (!_disposed && state.value != next) {
          state.value = next;
        }
      });
    } else {
      state.value = next;
    }
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.add(route);
    _sync();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.remove(route);
    _sync();
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.remove(route);
    _sync();
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final idx = oldRoute == null ? -1 : _routes.indexOf(oldRoute);
    if (idx >= 0) {
      if (newRoute != null) {
        _routes[idx] = newRoute;
      } else {
        _routes.removeAt(idx);
      }
    } else if (newRoute != null) {
      _routes.add(newRoute);
    }
    _sync();
  }
}

/// Верхняя полоса перетаскивания и кнопок окна поверх открытых модальных
/// маршрутов и полноэкранных страниц (в режиме своего заголовка).
class ModalWindowChrome extends StatelessWidget {
  const ModalWindowChrome({super.key, required this.opaque});

  static const double height = 40;

  /// Полноэкранная страница ([PageRoute]) закрывает [TabStrip] целиком —
  /// рисуем собственную подложку заголовка. Для модальных диалогов оставляем
  /// полосу прозрачной поверх приглушённой полосы вкладок.
  final bool opaque;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final row = Row(
      children: [
        const Expanded(
          child: DragToMoveArea(
            key: ValueKey('modal-title-drag'),
            child: SizedBox.expand(),
          ),
        ),
        if (!PlatformCapabilities.isMacOS)
          const WindowButtons(showTooltips: false),
      ],
    );
    return SizedBox(
      height: height,
      child: Material(
        type: opaque ? MaterialType.canvas : MaterialType.transparency,
        color: opaque ? scheme.surfaceContainer : Colors.transparent,
        child: opaque
            ? DecoratedBox(
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(color: scheme.outlineVariant),
                  ),
                ),
                child: row,
              )
            : row,
      ),
    );
  }
}

/// Читает [customTitleBarProvider], а при рендере изолированного виджета в
/// тестах без [ProviderScope] безопасно берёт дефолт платформы.
class CustomTitleBarBuilder extends StatelessWidget {
  const CustomTitleBarBuilder({super.key, required this.builder});

  final Widget Function(BuildContext context, bool customTitleBar) builder;

  static bool _hasScope(BuildContext context) =>
      context.findAncestorWidgetOfExactType<ProviderScope>() != null ||
      context.findAncestorWidgetOfExactType<UncontrolledProviderScope>() !=
          null;

  @override
  Widget build(BuildContext context) {
    if (!_hasScope(context)) {
      return builder(context, useCustomTitleBar(TitleBarMode.auto));
    }
    return Consumer(
      builder: (context, ref, _) =>
          builder(context, ref.watch(customTitleBarProvider)),
    );
  }
}

/// Отступы модального диалога с учётом верхней полосы своего заголовка.
EdgeInsets modalDialogInsetPadding(bool customTitleBar) => customTitleBar
    ? const EdgeInsets.fromLTRB(40, 44, 40, 24)
    : const EdgeInsets.symmetric(horizontal: 40, vertical: 24);

/// Делает шапку модального диалога (иконку или заголовок) зоной перетаскивания
/// окна на ПК при включённом своём заголовке.
class WindowDragRegion extends StatelessWidget {
  const WindowDragRegion({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return CustomTitleBarBuilder(
      builder: (context, custom) {
        if (!custom) return child;
        return GestureDetector(
          behavior: HitTestBehavior.translucent,
          onPanStart: (_) => windowManager.startDragging(),
          child: child,
        );
      },
    );
  }
}

/// Обёртка для неблокируемо-незакрываемых диалогов (`barrierDismissible: false`):
/// позволяет перетаскивать окно за любую точку затемнённого фона вокруг
/// карточки диалога, даже если край окна оказался за пределами экрана.
class DraggableModalSurface extends StatelessWidget {
  const DraggableModalSurface({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return CustomTitleBarBuilder(
      builder: (context, custom) {
        if (!custom) return child;
        return Stack(
          fit: StackFit.expand,
          children: [
            GestureDetector(
              key: const ValueKey('modal-backdrop-drag'),
              behavior: HitTestBehavior.translucent,
              onPanStart: (_) => windowManager.startDragging(),
            ),
            child,
          ],
        );
      },
    );
  }
}
