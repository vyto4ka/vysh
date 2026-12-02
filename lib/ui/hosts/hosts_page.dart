import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/app_strings.dart';
import '../motion/app_motion.dart';
import '../motion/expand_section.dart';
import '../motion/layered_switcher.dart';
import '../motion/sliver_reveal.dart';
import '../motion/smooth_scroll.dart';
import '../widgets/strings_context.dart';
import '../../domain/models/host.dart';
import '../../app/controllers/hosts_controller.dart';
import '../../app/controllers/settings_controller.dart';
import '../../app/controllers/tabs_controller.dart';
import '../../app/dependencies.dart';
import '../../infra/platform/desktop_env.dart';
import '../shell/ui_state.dart';
import '../widgets/context_menu.dart';
import 'host_card.dart';
import 'host_editor.dart';
import 'mxt_sessions_io.dart';
part 'hosts_page_widgets.dart';

class HostsPage extends ConsumerStatefulWidget {
  const HostsPage({super.key});

  @override
  ConsumerState<HostsPage> createState() => _HostsPageState();
}

class _HostsPageState extends ConsumerState<HostsPage> {
  final _search = TextEditingController();
  String _query = '';
  Timer? _pingTimer;
  DateTime _lastPing = DateTime.now();

  /// Свёрнутые группы хостов.
  final _collapsedGroups = <String>{};

  /// Хосты видны: открыта главная и окно не свёрнуто
  /// (или в настройках разрешено проверять и в фоне).
  bool get _visible {
    if (!ref.read(settingsProvider).pingOnlyVisible) return true;
    final life = WidgetsBinding.instance.lifecycleState;
    final shown =
        life == null ||
        life == AppLifecycleState.resumed ||
        life == AppLifecycleState.inactive;
    return shown &&
        ref.read(tabsProvider).isHome &&
        ref.read(homeSectionProvider) == 0;
  }

  void _ping() {
    if (!mounted ||
        !ref.read(settingsProvider).effectivePingHosts ||
        ref.read(hostsProvider).isEmpty) {
      return;
    }
    _lastPing = DateTime.now();
    ref.invalidate(reachabilityProvider);
  }

  /// Вернулись на главную после перерыва - обновим сразу, не дожидаясь таймера.
  void _pingIfStale() {
    final every = Duration(seconds: ref.read(settingsProvider).pingIntervalSec);
    if (DateTime.now().difference(_lastPing) >= every) _ping();
  }

  AppLifecycleListener? _life;

  /// Отмеченные для массовых действий хосты (id).
  final _selected = <String>{};

  /// Фокус для Esc / Delete во время выбора.
  final _keysFocus = FocusNode(debugLabel: 'hosts-selection');

  void _toggle(String id) {
    setState(() {
      if (!_selected.remove(id)) _selected.add(id);
    });
    if (_selected.isNotEmpty) _keysFocus.requestFocus();
  }

  void _toggleGroupFold(String groupKey) {
    HapticFeedback.selectionClick();
    setState(() {
      if (!_collapsedGroups.remove(groupKey)) {
        _collapsedGroups.add(groupKey);
      }
    });
  }

  void _clearSelection() => setState(_selected.clear);

  /// Подключиться к нескольким хостам; больше шести - переспрашиваем.
  Future<void> _connectMany(List<Host> hosts) async {
    if (hosts.isEmpty) return;
    if (hosts.length > 6) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          icon: const Icon(Icons.tab_outlined),
          title: Text(context.strings.openTabsTitle(hosts.length)),
          content: Text(context.strings.openTabsDesc),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(context.strings.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(context.strings.connect),
            ),
          ],
        ),
      );
      if (ok != true) return;
    }
    ref.read(tabsProvider.notifier).openHosts(hosts);
    _clearSelection();
  }

  Future<void> _deleteMany(List<Host> hosts) async {
    if (hosts.isEmpty) return;
    final scheme = Theme.of(context).colorScheme;
    final names = hosts.map((h) => h.title).toList();
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        icon: Icon(Icons.delete_outline, color: scheme.error),
        title: Text(context.strings.deleteHostsTitle(hosts.length)),
        content: Text(context.strings.deleteHostsDesc(names)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(context.strings.cancel),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: scheme.error,
              foregroundColor: scheme.onError,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: Text(context.strings.delete),
          ),
        ],
      ),
    );
    if (ok != true) return;
    ref.read(hostsProvider.notifier).removeMany(hosts.map((h) => h.id));
    _clearSelection();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.strings.hostsDeleted(hosts.length))),
      );
    }
  }

  Future<void> _importMxt({String? initialGroup}) => importMxtSessions(
    context,
    ref,
    initialGroup: initialGroup,
    onImportedToGroup: (group) {
      if (mounted && _collapsedGroups.remove(group)) {
        setState(() {});
      }
    },
  );

  Future<void> _exportGroupMxt(String groupKey, List<Host> hosts) =>
      exportMxtGroup(context, ref, groupName: groupKey, hosts: hosts);

  Future<void> _exportSelectedMxt(List<Host> selectedHosts) {
    final distinctGroups = selectedHosts.map((h) => h.group.trim()).toSet();
    final groupName = distinctGroups.length == 1 ? distinctGroups.first : '';
    return exportMxtGroup(
      context,
      ref,
      groupName: groupName,
      hosts: selectedHosts,
    );
  }

  @override
  void initState() {
    super.initState();
    _pingTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (_visible) _pingIfStale();
    });
    _life = AppLifecycleListener(
      onShow: () {
        if (_visible) _pingIfStale();
      },
    );
  }

  @override
  void dispose() {
    _pingTimer?.cancel();
    _life?.dispose();
    _search.dispose();
    _keysFocus.dispose();
    super.dispose();
  }

  bool _matches(Host h) {
    if (_query.isEmpty) return true;
    final q = _query.toLowerCase();
    return h.title.toLowerCase().contains(q) ||
        h.address.toLowerCase().contains(q) ||
        h.username.toLowerCase().contains(q) ||
        h.group.toLowerCase().contains(q);
  }

  void _connectQuick(Host host) {
    ref.read(tabsProvider.notifier).openHost(host);
    _search.clear();
    setState(() => _query = '');
  }

  @override
  Widget build(BuildContext context) {
    final hosts = ref.watch(hostsProvider);
    final lang = ref.watch(settingsProvider.select((s) => s.language));
    final strings = AppStrings.of(context, lang);

    ref.listen(tabsProvider.select((t) => t.isHome), (_, home) {
      if (home) _pingIfStale();
    });
    ref.listen(settingsProvider.select((s) => s.effectivePingHosts), (prev, on) {
      if (on && prev == false && _visible) _ping();
    });

    final filtered = hosts.where(_matches).toList();
    final quick = filtered.isEmpty ? Host.tryParseQuick(_query) : null;

    // Группировка: сначала именованные группы по алфавиту, затем «без группы».
    final groups = <String, List<Host>>{};
    for (final h in filtered) {
      groups.putIfAbsent(h.group.trim(), () => []).add(h);
    }
    final groupNames = groups.keys.toList()
      ..sort((a, b) {
        if (a.isEmpty) return 1;
        if (b.isEmpty) return -1;
        return a.toLowerCase().compareTo(b.toLowerCase());
      });
    for (final list in groups.values) {
      list.sort(
        (a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()),
      );
    }
    // Хосты могли удалить или изменить - берём только живые.
    final selectedHosts = hosts.where((h) => _selected.contains(h.id)).toList();
    final selecting = selectedHosts.isNotEmpty;

    final screenWidth = MediaQuery.sizeOf(context).width;
    final isCompact = screenWidth < 600 || DesktopEnv.isMobile;
    final showImportLabel = !isCompact && screenWidth >= 760;
    final buttonGap = isCompact ? 8.0 : 12.0;
    final localSupported = ref.watch(localShellLauncherProvider).supported;
    final showHeaders =
        groupNames.length > 1 || groupNames.any((g) => g.isNotEmpty);

    return CallbackShortcuts(
      bindings: {
        if (selecting)
          const SingleActivator(LogicalKeyboardKey.escape): _clearSelection,
        if (selecting)
          const SingleActivator(LogicalKeyboardKey.delete): () =>
              _deleteMany(selectedHosts),
      },
      child: Focus(
        focusNode: _keysFocus,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            isCompact ? 16 : 28,
            isCompact ? 12 : 20,
            isCompact ? 16 : 28,
            0,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              FadeSlideSwitcher(
                offset: const Offset(0, -0.08),
                alignment: Alignment.centerLeft,
                child: selecting
                    ? _SelectionBar(
                        key: const ValueKey('sel'),
                        count: selectedHosts.length,
                        allSelected: filtered.every(
                          (h) => _selected.contains(h.id),
                        ),
                        onSelectAll: () => setState(
                          () => _selected.addAll(filtered.map((h) => h.id)),
                        ),
                        onClear: _clearSelection,
                        onExport: () => _exportSelectedMxt(selectedHosts),
                        onConnect: () => _connectMany(selectedHosts),
                        onDelete: () => _deleteMany(selectedHosts),
                      )
                    : KeyedSubtree(
                        key: const ValueKey('search'),
                        child: Row(
                          children: [
                            Expanded(
                              child: Align(
                                alignment: Alignment.centerLeft,
                                child: ConstrainedBox(
                                  constraints: BoxConstraints(
                                    maxWidth: isCompact ? double.infinity : 360,
                                  ),
                                  child: SearchBar(
                                    controller: _search,
                                    focusNode: ref.watch(
                                      hostSearchFocusProvider,
                                    ),
                                    hintText: isCompact
                                        ? strings.searchHostsHintMobile
                                        : strings.searchHostsHintDesktop,
                                    elevation: const WidgetStatePropertyAll(0),
                                    constraints: const BoxConstraints(
                                      minHeight: 44,
                                    ),
                                    leading: const Icon(Icons.search),
                                    trailing: [
                                      AnimatedSwitcher(
                                        duration: AppMotion.duration(
                                          context,
                                          AppMotion.durationFast,
                                        ),
                                        transitionBuilder: (child, anim) =>
                                            ScaleTransition(
                                              scale: anim,
                                              child: FadeTransition(
                                                opacity: anim,
                                                child: child,
                                              ),
                                            ),
                                        child: _query.isNotEmpty
                                            ? IconButton(
                                                key: const ValueKey('clear'),
                                                icon: const Icon(Icons.close),
                                                onPressed: () {
                                                  _search.clear();
                                                  setState(() => _query = '');
                                                },
                                              )
                                            : const SizedBox.shrink(
                                                key: ValueKey('empty'),
                                              ),
                                      ),
                                    ],
                                    onChanged: (v) =>
                                        setState(() => _query = v.trim()),
                                    onSubmitted: (_) {
                                      if (filtered.length == 1) {
                                        ref
                                            .read(tabsProvider.notifier)
                                            .openHost(filtered.first);
                                      } else if (quick != null) {
                                        _connectQuick(quick);
                                      }
                                    },
                                  ),
                                ),
                              ),
                            ),
                            SizedBox(width: buttonGap),
                            if (localSupported) ...[
                              if (isCompact)
                                IconButton.outlined(
                                  onPressed: () => ref
                                      .read(tabsProvider.notifier)
                                      .openLocal(),
                                  tooltip: strings.localTerminal,
                                  icon: const Icon(Icons.terminal),
                                )
                              else
                                OutlinedButton.icon(
                                  onPressed: () => ref
                                      .read(tabsProvider.notifier)
                                      .openLocal(),
                                  icon: const Icon(Icons.terminal),
                                  label: Text(strings.localTerminal),
                                ),
                              SizedBox(width: buttonGap),
                            ],
                            if (showImportLabel)
                              Tooltip(
                                message: strings.importMxtTooltip,
                                child: OutlinedButton.icon(
                                  key: const ValueKey('import-mxt'),
                                  onPressed: _importMxt,
                                  icon: const Icon(
                                    Icons.file_download_outlined,
                                  ),
                                  label: Text(strings.importMxtButton),
                                ),
                              )
                            else
                              IconButton.outlined(
                                key: const ValueKey('import-mxt'),
                                onPressed: _importMxt,
                                tooltip: strings.importMxtTooltip,
                                icon: const Icon(Icons.file_download_outlined),
                              ),
                            SizedBox(width: buttonGap),
                            if (isCompact)
                              IconButton.filled(
                                onPressed: () => showHostEditor(context),
                                tooltip: strings.newHost,
                                icon: const Icon(Icons.add),
                              )
                            else
                              FilledButton.icon(
                                onPressed: () => showHostEditor(context),
                                icon: const Icon(Icons.add),
                                label: Text(strings.newHost),
                              ),
                          ],
                        ),
                      ),
              ),
              SizedBox(height: isCompact ? 14 : 20),
              Expanded(
                child: FadeSlideSwitcher(
                  alignment: Alignment.topCenter,
                  offset: const Offset(0, 0.02),
                  child: hosts.isEmpty
                      ? _EmptyState(
                          key: const ValueKey('empty-hosts'),
                          strings: strings,
                          onAdd: () => showHostEditor(context),
                          onImport: _importMxt,
                        )
                      : filtered.isEmpty
                      ? _NoResults(
                          key: const ValueKey('no-results'),
                          query: _query,
                          quick: quick,
                          strings: strings,
                          onQuick: _connectQuick,
                        )
                      : KeyedSubtree(
                          key: const ValueKey('hosts-grid'),
                          child: ScrollEdgeFade(
                            top: 20,
                            bottom: 16,
                            child: SmoothScroll(
                              builder: (context, controller) => CustomScrollView(
                                controller: controller,
                                slivers: [
                                  for (final g in groupNames) ...[
                                    if (showHeaders)
                                      SliverToBoxAdapter(
                                        child: _GroupHeader(
                                          name: g.isEmpty ? strings.noGroup : g,
                                          hosts: groups[g]!,
                                          selected: _selected,
                                          collapsed:
                                              _query.isEmpty &&
                                              _collapsedGroups.contains(g),
                                          onToggleFold: () =>
                                              _toggleGroupFold(g),
                                          onConnectAll: () =>
                                              _connectMany(groups[g]!),
                                          onSelectAll: () => setState(() {
                                            final ids = groups[g]!.map(
                                              (h) => h.id,
                                            );
                                            if (groups[g]!.every(
                                              (h) => _selected.contains(h.id),
                                            )) {
                                              _selected.removeAll(ids);
                                            } else {
                                              _selected.addAll(ids);
                                            }
                                            if (_selected.isNotEmpty) {
                                              _keysFocus.requestFocus();
                                            }
                                          }),
                                          onImportGroup: () =>
                                              _importMxt(initialGroup: g),
                                          onExportGroup: () =>
                                              _exportGroupMxt(g, groups[g]!),
                                          onDeleteAll: () =>
                                              _deleteMany(groups[g]!),
                                        ),
                                      ),
                                    _CollapsibleGroupSliver(
                                      key: ValueKey('group-sliver-$g'),
                                      collapsed:
                                          showHeaders &&
                                          _query.isEmpty &&
                                          _collapsedGroups.contains(g),
                                      sliver: SliverGrid(
                                        gridDelegate:
                                            SliverGridDelegateWithMaxCrossAxisExtent(
                                              maxCrossAxisExtent: isCompact
                                                  ? 600
                                                  : 380,
                                              mainAxisExtent: 84,
                                              crossAxisSpacing: 12,
                                              mainAxisSpacing: 10,
                                            ),
                                        delegate: SliverChildBuilderDelegate((
                                          context,
                                          i,
                                        ) {
                                          final h = groups[g]![i];
                                          return HostCard(
                                            key: ValueKey(h.id),
                                            host: h,
                                            selected: _selected.contains(h.id),
                                            selecting: selecting,
                                            onToggleSelect: () => _toggle(h.id),
                                          );
                                        }, childCount: groups[g]!.length),
                                      ),
                                    ),
                                    const SliverToBoxAdapter(
                                      child: SizedBox(height: 20),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
