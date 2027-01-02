import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/controllers/hosts_controller.dart';
import '../../app/controllers/settings_controller.dart';
import '../../domain/models/host.dart';
import '../../domain/services/mobaxterm_sessions.dart';
import '../../infra/platform/capabilities.dart';
import '../../infra/platform/desktop_env.dart';
import '../../infra/platform/local_files.dart';
import '../../l10n/app_strings.dart';
import '../widgets/window_drag_area.dart';

/// Выбрать файл `.mxtsessions` / `.moba` / `.ini`, показать диалог выбора
/// целевой группы и сразу добавить SSH-хосты в профиль.
Future<void> importMxtSessions(
  BuildContext context,
  WidgetRef ref, {
  String? initialGroup,
  ValueChanged<String>? onImportedToGroup,
}) async {
  final lang = ref.read(settingsProvider).language;
  final strings = AppStrings.of(context, lang);
  final messenger = ScaffoldMessenger.of(context);
  final isMobile = DesktopEnv.isMobile;

  final file = await openFile(
    confirmButtonText: strings.choose,
    acceptedTypeGroups: [
      XTypeGroup(
        label: 'MobaXterm sessions',
        extensions: const ['mxtsessions', 'moba', 'ini'],
        mimeTypes: isMobile
            ? const ['application/octet-stream', 'text/plain']
            : null,
        uniformTypeIdentifiers: const ['public.data', 'public.plain-text'],
      ),
    ],
  );
  if (file == null) return;

  final MxtParsedFile parsed;
  try {
    final length = await file.length();
    if (length > mxtMaxFileBytes) {
      throw const MxtImportException(MxtImportError.tooLarge);
    }
    final bytes = await file.readAsBytes();
    parsed = parseMxtSessionsBytes(bytes);
  } on MxtImportException catch (e) {
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          strings.mxtImportFailure(e, mxtMaxFileBytes ~/ (1024 * 1024)),
        ),
      ),
    );
    return;
  } on Object catch (e) {
    messenger.showSnackBar(
      SnackBar(content: Text(strings.mxtFileFailed('$e'))),
    );
    return;
  }

  if (!context.mounted) return;
  final decision = await showMxtImportDialog(
    context,
    parsed: parsed,
    fileName: file.name,
    existingHosts: ref.read(hostsProvider),
    existingGroups: ref.read(hostGroupsProvider),
    initialGroup: initialGroup,
    strings: strings,
  );
  if (decision == null || decision.hosts.isEmpty) return;

  ref.read(hostsProvider.notifier).addMany(decision.hosts);
  onImportedToGroup?.call(decision.group);
  messenger.showSnackBar(
    SnackBar(
      content: Text(
        strings.mxtImportedToast(decision.hosts.length, decision.group),
      ),
    ),
  );
}

/// Экспортировать группу (или произвольный набор хостов) в файл `.mxtsessions`.
Future<void> exportMxtGroup(
  BuildContext context,
  WidgetRef ref, {
  required String groupName,
  required List<Host> hosts,
}) async {
  if (hosts.isEmpty) return;
  final lang = ref.read(settingsProvider).language;
  final strings = AppStrings.of(context, lang);
  final messenger = ScaffoldMessenger.of(context);

  final bytes = encodeMxtGroupBytes(groupName, hosts);
  final suggestedName = suggestedMxtFileName(groupName);

  try {
    if (PlatformCapabilities.nativeSaveDocument) {
      final uri = await LocalFiles.saveDocument(
        bytes,
        suggestedName,
        'application/octet-stream',
      );
      if (uri == null) return;
    } else {
      final location = await getSaveLocation(
        suggestedName: suggestedName,
        confirmButtonText: strings.save,
        acceptedTypeGroups: const [
          XTypeGroup(label: 'MobaXterm sessions', extensions: ['mxtsessions']),
        ],
      );
      if (location == null) return;
      var outPath = location.path;
      final base = outPath.split(RegExp(r'[\\/]')).last;
      if (!base.contains('.')) {
        outPath = '$outPath.mxtsessions';
      }
      final tmp = File('$outPath.vysh-tmp');
      await tmp.writeAsBytes(bytes, flush: true);
      await tmp.rename(outPath);
    }
    messenger.showSnackBar(
      SnackBar(content: Text(strings.mxtExportedToast(hosts.length))),
    );
  } on Object catch (e) {
    messenger.showSnackBar(
      SnackBar(content: Text(strings.mxtFileFailed('$e'))),
    );
  }
}

/// Показать диалог подтверждения импорта `.mxtsessions` с выбором группы.
Future<({List<Host> hosts, String group})?> showMxtImportDialog(
  BuildContext context, {
  required MxtParsedFile parsed,
  required String fileName,
  required List<Host> existingHosts,
  required List<String> existingGroups,
  required AppStrings strings,
  String? initialGroup,
}) {
  return showDialog<({List<Host> hosts, String group})>(
    context: context,
    builder: (context) => _MxtImportDialog(
      parsed: parsed,
      fileName: fileName,
      existingHosts: existingHosts,
      existingGroups: existingGroups,
      strings: strings,
      initialGroup: initialGroup,
    ),
  );
}

class _MxtImportDialog extends StatefulWidget {
  const _MxtImportDialog({
    required this.parsed,
    required this.fileName,
    required this.existingHosts,
    required this.existingGroups,
    required this.strings,
    this.initialGroup,
  });

  final MxtParsedFile parsed;
  final String fileName;
  final List<Host> existingHosts;
  final List<String> existingGroups;
  final AppStrings strings;
  final String? initialGroup;

  @override
  State<_MxtImportDialog> createState() => _MxtImportDialogState();
}

class _MxtImportDialogState extends State<_MxtImportDialog> {
  late final String _suggested = widget.parsed.suggestedGroup(widget.fileName);
  late final TextEditingController _group = TextEditingController(
    text: widget.initialGroup ?? _suggested,
  );
  bool _skipDuplicates = false;
  bool _preserveSubfolders = false;

  late final int _duplicateCount =
      widget.parsed.sshSessions.length -
      widget.parsed
          .buildHosts(
            targetGroup: '',
            skipDuplicates: true,
            existingHosts: widget.existingHosts,
          )
          .length;

  late final List<String> _groupChoices = _buildGroupChoices();

  List<String> _buildGroupChoices() {
    final seen = <String>{};
    final result = <String>[];
    void add(String g) {
      final t = g.trim();
      if (t.isNotEmpty && seen.add(t.toLowerCase())) {
        result.add(t);
      }
    }

    if (widget.initialGroup != null) add(widget.initialGroup!);
    add(_suggested);
    for (final g in widget.existingGroups) {
      add(g);
    }
    return result;
  }

  List<Host> _previewHosts() => widget.parsed.buildHosts(
    targetGroup: _group.text,
    preserveSubfolders: _preserveSubfolders,
    skipDuplicates: _skipDuplicates,
    existingHosts: widget.existingHosts,
  );

  void _submit() {
    final hosts = _previewHosts();
    if (hosts.isEmpty) return;
    Navigator.of(
      context,
    ).pop((hosts: hosts, group: _preserveSubfolders ? '' : _group.text.trim()));
  }

  @override
  void dispose() {
    _group.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final s = widget.strings;
    final subfolders = widget.parsed.distinctSubfolders;
    final hosts = _previewHosts();
    final currentGroup = _group.text.trim();

    return CustomTitleBarBuilder(
      builder: (context, custom) => AlertDialog(
        insetPadding: modalDialogInsetPadding(custom),
        icon: WindowDragRegion(
          child: Icon(
            Icons.file_download_outlined,
            color: scheme.primary,
            size: 28,
          ),
        ),
        title: WindowDragRegion(child: Text(s.mxtImportTitle)),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440, minWidth: 300),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  s.mxtImportSummary(
                    widget.parsed.sshSessions.length,
                    widget.parsed.skippedNonSsh,
                  ),
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: _group,
                  autofocus: true,
                  onChanged: (_) => setState(() {}),
                  onSubmitted: (_) => _submit(),
                  decoration: InputDecoration(
                    labelText: s.mxtTargetGroupField,
                    helperText: s.mxtTargetGroupHelper,
                    prefixIcon: const Icon(Icons.folder_outlined),
                    suffixIcon: currentGroup.isEmpty
                        ? null
                        : IconButton(
                            tooltip: s.clear,
                            icon: const Icon(Icons.close, size: 18),
                            onPressed: () => setState(_group.clear),
                          ),
                    filled: true,
                    fillColor: scheme.surfaceContainerHighest.withValues(
                      alpha: 0.45,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide.none,
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide(color: scheme.primary, width: 1.5),
                    ),
                  ),
                ),
                if (_groupChoices.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final g in _groupChoices)
                        ChoiceChip(
                          label: Text(g),
                          selected: currentGroup == g,
                          onSelected: (on) => setState(() {
                            _group.text = on ? g : '';
                            _group.selection = TextSelection.collapsed(
                              offset: _group.text.length,
                            );
                          }),
                        ),
                    ],
                  ),
                ],
                if (_duplicateCount > 0 || subfolders.length > 1) ...[
                  const SizedBox(height: 8),
                  if (_duplicateCount > 0)
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      dense: true,
                      value: _skipDuplicates,
                      onChanged: (v) =>
                          setState(() => _skipDuplicates = v ?? false),
                      title: Text(
                        s.mxtSkipDuplicates(_duplicateCount),
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  if (subfolders.length > 1)
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      dense: true,
                      value: _preserveSubfolders,
                      onChanged: (v) =>
                          setState(() => _preserveSubfolders = v ?? false),
                      title: Text(
                        s.mxtPreserveSubfolders(subfolders.length),
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: hosts.isEmpty ? null : _submit,
            child: Text(
              s.mxtImportAction(hosts.length),
              style: const TextStyle(
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
