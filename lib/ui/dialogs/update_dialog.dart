import 'dart:async' show unawaited;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/controllers/settings_controller.dart';
import '../../app/controllers/tabs_controller.dart';
import '../../app/controllers/update_controller.dart';
import '../../infra/platform/capabilities.dart';
import '../../infra/platform/window_placement.dart';
import '../../infra/update/update_installer.dart';
import '../../infra/update/update_service.dart';
import '../motion/app_motion.dart';
import '../motion/expand_section.dart';
import '../motion/smooth_scroll.dart';
import '../shell/ui_state.dart';
import '../widgets/strings_context.dart';
import '../widgets/window_drag_area.dart';

/// Окно «Доступно обновление»: версии, размер, что нового, прогресс
/// скачивания и применение. Скачивание с проверкой SHA-256; установка
/// на Windows и Linux перезапускает приложение.
Future<void> showUpdateDialog(BuildContext context, UpdateInfo info) async {
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (context) => _UpdateDialog(info: info),
  );
}

bool _updateDialogOpen = false;

/// Всплывающее окно о новой версии (не чаще, чем разрешено настройками).
/// Пропущенная версия не всплывает; ручная проверка в настройках её
/// показывает.
Future<void> autoPromptForUpdate(
  BuildContext context,
  WidgetRef ref,
  UpdateInfo info,
) async {
  if (_updateDialogOpen) return;
  if (await UpdateService.isSkipped(info.latestVersion)) return;
  final days = ref.read(settingsProvider).updatePromptDays;
  if (!await UpdateService.autoPromptDue(days)) return;
  if (!context.mounted) return;
  await UpdateService.markAutoPrompted();
  if (!context.mounted) return;
  if (_updateDialogOpen) return;
  _updateDialogOpen = true;
  try {
    await showUpdateDialog(context, info);
  } finally {
    _updateDialogOpen = false;
  }
}

/// Заметки релиза: HTML-теги и разметка Markdown из CHANGELOG → простой текст.
@visibleForTesting
String sanitizeReleaseNotes(String raw) {
  var text = raw.replaceAll('\r\n', '\n');
  // Служебную шапку загрузок, памятку первичной установки и плашку сравнения
  // версий со страницы релиза в компактном диалоге обновления не дублируем.
  text = text.replaceAll(
    RegExp(
      r'<!--\s*downloads\s*-->[\s\S]*?<!--\s*/downloads\s*-->',
      caseSensitive: false,
    ),
    '',
  );
  text = text.replaceAll(
    RegExp(
      r'<!--\s*install\s*-->[\s\S]*?<!--\s*/install\s*-->',
      caseSensitive: false,
    ),
    '',
  );
  text = text.replaceAll(
    RegExp(
      r'<!--\s*compare\s*-->[\s\S]*?<!--\s*/compare\s*-->',
      caseSensitive: false,
    ),
    '',
  );
  // Табличная плашка с версиями/сборками по платформам и строка контрольных
  // сумм — на случай релизов без HTML-маркеров или ручной правки на GitHub.
  text = text.replaceAllMapped(
    RegExp(
      r'^\s*\|[^\n]*\|\s*\n\s*\|[\s:\-|]+\|\s*\n(?:\s*\|[^\n]*\|\s*(?:\n|$))*',
      multiLine: true,
    ),
    (m) {
      final block = m.group(0)!;
      return RegExp(
            r'\.(?:zip|tar\.gz|dmg|apk|ipa|deb|rpm|appimage)\b|PKGBUILD|releases/download/',
            caseSensitive: false,
          ).hasMatch(block)
          ? ''
          : block;
    },
  );
  text = text.replaceAll(
    RegExp(
      r'^[^\n]*\bSHA256SUMS\b[^\n]*$',
      multiLine: true,
      caseSensitive: false,
    ),
    '',
  );
  // Раздел установки из старых релизов (до перехода на <!-- install -->).
  text = text.replaceAll(
    RegExp(r'^#{1,6}\s*📦[^\n]*(?:\n(?!#{1,6}\s).*)*', multiLine: true),
    '',
  );
  // Подвал со сравнением версий «Все изменения: vX.Y.Z…vA.B.C (...)».
  text = text.replaceAll(
    RegExp(r'^[^\n]*https?://[^\s)]+/compare/[^\n]*$', multiLine: true),
    '',
  );
  text = text.replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n');
  text = text.replaceAll(RegExp(r'</?p[^>]*>', caseSensitive: false), '\n');
  text = text.replaceAll(
    RegExp(r'</?(details|summary)>', caseSensitive: false),
    '',
  );
  text = text.replaceAll(RegExp(r'<h([1-6])>', caseSensitive: false), '\n');
  text = text.replaceAll(RegExp(r'</h[1-6]>', caseSensitive: false), '\n');
  // Разметку старых бейджей-кнопок загрузки тоже выкидываем.
  text = text.replaceAll(
    RegExp(r'^\s*\[!\[[^\]]*\]\([^)]*\)\]\([^)]*\)\s*$', multiLine: true),
    '',
  );
  text = text.replaceAll(RegExp(r'<[^>]+>'), '');
  text = text
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'");
  // Ссылки вида [текст](https://…) → текст (https://…): пакета Markdown нет.
  text = text.replaceAllMapped(
    RegExp(r'\[([^\]]+)\]\((https?://[^)]+)\)'),
    (m) => '${m.group(1)} (${m.group(2)})',
  );
  text = text.replaceAll(RegExp(r'^#{1,6}\s+', multiLine: true), '');
  text = text.replaceAllMapped(
    RegExp(r'\*\*([^*\n]+)\*\*'),
    (m) => m.group(1)!,
  );
  text = text.replaceAllMapped(RegExp(r'`([^`\n]+)`'), (m) => m.group(1)!);
  text = text.replaceAll(RegExp(r'\n{3,}'), '\n\n');
  return text.trim();
}

class _UpdateDialog extends ConsumerStatefulWidget {
  const _UpdateDialog({required this.info});

  final UpdateInfo info;

  @override
  ConsumerState<_UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends ConsumerState<_UpdateDialog> {
  late UpdateInfo _info = widget.info;
  bool _downloading = false;
  bool _applying = false;
  double _progress = 0;
  String? _error;
  String? _lastError;

  @override
  void initState() {
    super.initState();
    unawaited(_refreshLatestInBackground());
  }

  Future<void> _refreshLatestInBackground() async {
    final fresh = await UpdateService.refreshIfNewer(_info);
    if (!mounted || _downloading) return;
    if (fresh.latestVersion != _info.latestVersion) {
      ref.invalidate(updateInfoProvider);
      setState(() => _info = fresh);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final s = context.strings;
    final custom = ref.watch(customTitleBarProvider);
    final info = _info;
    final notes = info.releaseNotes;
    final cleanNotes = notes != null && notes.isNotEmpty
        ? sanitizeReleaseNotes(notes)
        : null;
    final managedHint = s.updateManagedHint(info.managedInstall);
    if (_error != null) _lastError = _error;
    final displayError = _error ?? _lastError;

    return DraggableModalSurface(
      child: AlertDialog(
        insetPadding: modalDialogInsetPadding(custom),
        icon: WindowDragRegion(
          child: Icon(
            Icons.system_update_rounded,
            color: scheme.primary,
            size: 32,
          ),
        ),
        title: WindowDragRegion(child: Text(s.updateTitle)),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                WindowDragRegion(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'vysh ${info.currentVersion} → ${info.displayLatestVersion}',
                        style: theme.textTheme.titleSmall,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        s.updateSize(info.formattedSize),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                if (managedHint != null) ...[
                  const SizedBox(height: 12),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: scheme.secondaryContainer,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      managedHint,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSecondaryContainer,
                      ),
                    ),
                  ),
                ],
                if (cleanNotes != null && cleanNotes.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Container(
                    width: double.infinity,
                    constraints: const BoxConstraints(maxHeight: 200),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: SmoothScroll(
                      builder: (context, controller) => SingleChildScrollView(
                        controller: controller,
                        child: SelectableText(
                          cleanNotes,
                          style: theme.textTheme.bodySmall?.copyWith(
                            height: 1.4,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
                ExpandSection(
                  expanded: _downloading,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _applying || _progress <= 0
                            ? const LinearProgressIndicator()
                            : TweenAnimationBuilder<double>(
                                tween: Tween<double>(
                                  end: _progress.clamp(0.0, 1.0),
                                ),
                                duration: AppMotion.duration(
                                  context,
                                  const Duration(milliseconds: 140),
                                ),
                                curve: Curves.easeOut,
                                builder: (context, val, _) =>
                                    LinearProgressIndicator(value: val),
                              ),
                        const SizedBox(height: 6),
                        Text(
                          _statusLabel(context),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                ExpandSection(
                  expanded: _error != null,
                  child: displayError == null
                      ? const SizedBox.shrink()
                      : Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: scheme.errorContainer,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              displayError,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: scheme.onErrorContainer,
                              ),
                            ),
                          ),
                        ),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: _downloading
                ? null
                : () async {
                    await UpdateService.skipVersion(info.latestVersion);
                    if (context.mounted) Navigator.pop(context);
                  },
            child: Text(
              s.updateSkip,
              style: TextStyle(color: scheme.onSurfaceVariant),
            ),
          ),
          TextButton(
            onPressed: _downloading ? null : () => Navigator.pop(context),
            child: Text(s.updateLater),
          ),
          FilledButton(
            onPressed: _downloading ? null : _downloadAndInstall,
            child: Text(
              info.managedInstall != ManagedInstallKind.none
                  ? s.updateOpenRelease
                  : (info.openInBrowser ? s.updateOpenDownload : s.updateNow),
            ),
          ),
        ],
      ),
    );
  }

  String _statusLabel(BuildContext context) {
    final s = context.strings;
    if (_applying) return s.updateApplying;
    if (_progress > 0) return '${(_progress * 100).toInt()}%';
    return s.updateDownloading;
  }

  Future<void> _downloadAndInstall() async {
    final s = context.strings;
    setState(() {
      _downloading = true;
      _applying = false;
      _progress = 0;
      _error = null;
    });

    try {
      final target = await UpdateService.refreshIfNewer(_info);
      if (mounted && target.latestVersion != _info.latestVersion) {
        ref.invalidate(updateInfoProvider);
        setState(() => _info = target);
      }
      final restarting = await UpdateInstaller.downloadAndInstall(
        target,
        onProgress: (received, total) {
          if (total > 0 && mounted) {
            setState(() {
              _progress = received / total;
              // Скачано - дальше проверка хеша и применение.
              _applying = received >= total;
            });
          }
        },
        beforeRestart: () async {
          if (PlatformCapabilities.desktopWindow) {
            try {
              await WindowPlacement.instance.flush();
            } catch (_) {}
          }
          try {
            final ctrl = ref.read(tabsProvider.notifier);
            for (final tab in ref.read(tabsProvider).tabs.toList()) {
              ctrl.close(tab.id);
            }
          } catch (_) {}
        },
      );
      // restarting = приложение сейчас перезапустится (exit уже вызван).
      if (restarting) return;
      if (mounted) {
        setState(() => _downloading = false);
        Navigator.pop(context);
      }
    } catch (e) {
      // Ловим всё: необработанная ошибка (HttpException, PlatformException
      // от установщика APK, ProcessException...) оставила бы окно с
      // выключенными кнопками, а закрыть его нельзя (barrierDismissible).
      if (mounted) {
        setState(() {
          _downloading = false;
          _applying = false;
          _error = e is UpdateInstallException
              ? s.updateInstallFailure(e)
              : s.updateInstallUnexpected('$e');
        });
      }
    }
  }
}
