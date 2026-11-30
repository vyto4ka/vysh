import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:screen_retriever/screen_retriever.dart';
import 'package:window_manager/window_manager.dart';

import '../storage/json_store.dart';
import 'desktop_env.dart';

/// Запоминает размер, позицию и «развёрнуто» окна между запусками.
///
/// * Windows / X11: восстанавливаем и позицию, зажимая размер и координаты
///   внутри рабочей области монитора; если сохранённый монитор отключён —
///   центрируем на мониторе под курсором.
/// * Wayland и тайлинговые WM: только размер — позицию решает композитор.
class WindowPlacement with WindowListener {
  WindowPlacement._();
  static final instance = WindowPlacement._();

  static const defaultSize = Size(1200, 760);
  static const minSize = Size(640, 420);

  final _store = JsonStore('window.json');
  Timer? _debounce;
  Rect? _normalBounds;
  bool _maximized = false;

  bool get _canPosition => !DesktopEnv.isWayland && !DesktopEnv.isTiling;

  /// Подбирает размер и положение окна внутри рабочей области монитора:
  /// сжимает габариты под доступную высоту/ширину экрана (чтобы при высоком
  /// масштабировании DPI заголовок не уходил за верхний край) и задвигает
  /// частично вылезшее окно обратно целиком в рабочую область.
  @visibleForTesting
  static Rect fitBoundsToDisplays({
    Rect? saved,
    Size defaultSize = defaultSize,
    Size minSize = minSize,
    required List<Rect> workAreas,
    Offset? cursor,
  }) {
    final targetSize = saved?.size ?? defaultSize;
    if (workAreas.isEmpty) {
      return Offset.zero & targetSize;
    }

    Rect? chosen;
    var restorePosition = false;

    if (saved != null) {
      var bestArea = 0.0;
      for (final area in workAreas) {
        final overlap = area.intersect(saved);
        if (overlap.width > 0 && overlap.height > 0) {
          final score = overlap.width * overlap.height;
          if (score > bestArea) {
            bestArea = score;
            chosen = area;
          }
        }
      }
      if (chosen != null) {
        final overlap = chosen.intersect(saved);
        restorePosition = overlap.width >= 100 && overlap.height >= 20;
      }
    }

    if (chosen == null || !restorePosition) {
      chosen = cursor == null
          ? workAreas.first
          : workAreas.firstWhere(
              (area) => area.contains(cursor),
              orElse: () => workAreas.first,
            );
    }

    final maxW = chosen.width > 0 ? chosen.width : targetSize.width;
    final maxH = chosen.height > 0 ? chosen.height : targetSize.height;
    final minW = math.min(minSize.width, maxW);
    final minH = math.min(minSize.height, maxH);
    final w = targetSize.width.clamp(minW, maxW);
    final h = targetSize.height.clamp(minH, maxH);

    if (saved != null && restorePosition) {
      final x = saved.left.clamp(chosen.left, chosen.right - w);
      final y = saved.top.clamp(chosen.top, chosen.bottom - h);
      return Rect.fromLTWH(x, y, w, h);
    }

    final x = chosen.left + (chosen.width - w) / 2;
    final y = chosen.top + (chosen.height - h) / 2;
    return Rect.fromLTWH(x, y, w, h);
  }

  /// Вызывать до показа окна. Возвращает true, если окно нужно развернуть
  /// (делается после show - иначе Windows покажет его раньше времени).
  Future<bool> restore() async {
    final raw = _store.readSync();
    Rect? saved;
    var maximized = false;
    if (raw is Map) {
      final x = (raw['x'] as num?)?.toDouble();
      final y = (raw['y'] as num?)?.toDouble();
      final w = (raw['w'] as num?)?.toDouble();
      final h = (raw['h'] as num?)?.toDouble();
      if (w != null && h != null && w >= minSize.width && h >= minSize.height) {
        saved = Rect.fromLTWH(x ?? 0, y ?? 0, w, h);
      }
      maximized = raw['maximized'] == true;
    }

    final (workAreas, cursor) = await _readWorkAreas();
    final fitted = fitBoundsToDisplays(
      saved: _canPosition ? saved : null,
      workAreas: workAreas,
      cursor: cursor,
    );
    if (_canPosition && workAreas.isNotEmpty) {
      await windowManager.setBounds(fitted);
    } else {
      await windowManager.setSize(fitted.size);
      if (_canPosition) {
        try {
          await windowManager.center();
        } catch (_) {}
      }
    }
    _normalBounds = await windowManager.getBounds();
    windowManager.addListener(this);
    _maximized = maximized && !DesktopEnv.isTiling;
    return _maximized;
  }

  Future<(List<Rect>, Offset?)> _readWorkAreas() async {
    final areas = <Rect>[];
    Offset? cursor;
    try {
      final primary = await screenRetriever.getPrimaryDisplay();
      final primaryRect =
          (primary.visiblePosition ?? Offset.zero) &
          (primary.visibleSize ?? primary.size);
      if (primaryRect.width > 0 && primaryRect.height > 0) {
        areas.add(primaryRect);
      }
      final displays = await screenRetriever.getAllDisplays();
      for (final d in displays) {
        final rect =
            (d.visiblePosition ?? Offset.zero) & (d.visibleSize ?? d.size);
        if (rect.width > 0 && rect.height > 0 && !areas.contains(rect)) {
          areas.add(rect);
        }
      }
    } catch (_) {}
    try {
      cursor = await screenRetriever.getCursorScreenPoint();
    } catch (_) {}
    return (areas, cursor);
  }

  void _scheduleSave() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 600), _save);
  }

  /// Немедленно сохранить геометрию окна перед закрытием/скрытием.
  Future<void> flush() async {
    _debounce?.cancel();
    _debounce = null;
    await _save();
  }

  Future<void> _save() async {
    try {
      _maximized = await windowManager.isMaximized();
      // Пока окно развёрнуто - помним прежние «нормальные» размеры.
      if (!_maximized && !await windowManager.isMinimized()) {
        _normalBounds = await windowManager.getBounds();
      }
      final b = _normalBounds;
      if (b == null) return;
      await _store.write({
        if (_canPosition) 'x': b.left,
        if (_canPosition) 'y': b.top,
        'w': b.width,
        'h': b.height,
        'maximized': _maximized,
      });
    } catch (_) {}
  }

  @override
  void onWindowMoved() => _scheduleSave();
  @override
  void onWindowResized() => _scheduleSave();
  // На Linux «…ed»-событий нет - слушаем непрерывные и откладываем сохранение.
  @override
  void onWindowMove() {
    if (!kIsWeb && Platform.isLinux) _scheduleSave();
  }

  @override
  void onWindowResize() {
    if (!kIsWeb && Platform.isLinux) _scheduleSave();
  }

  @override
  void onWindowMaximize() => _scheduleSave();
  @override
  void onWindowUnmaximize() => _scheduleSave();
}
