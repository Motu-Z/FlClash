import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app_proxy_models.dart';
import 'app_proxy_provider.dart';
import 'app_proxy_rules.dart';

class AppProxyView extends ConsumerStatefulWidget {
  const AppProxyView({super.key});

  @override
  ConsumerState<AppProxyView> createState() => _AppProxyViewState();
}

class _AppProxyViewState extends ConsumerState<AppProxyView>
    with RouteSettledMixin<AppProxyView>, WidgetsBindingObserver {
  static const _autoRefreshInterval = Duration(seconds: 5);
  Timer? _refreshTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    _stopAutoRefresh();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (_isCurrentRoute) {
        unawaited(
          ref
              .read(appProxyProvider.notifier)
              .refreshProcesses(background: true),
        );
        _startAutoRefresh();
      }
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _stopAutoRefresh();
    }
  }

  bool get _isCurrentRoute => ModalRoute.of(context)?.isCurrent ?? true;

  void _startAutoRefresh() {
    _refreshTimer?.cancel();
    _refreshTimer = Timer.periodic(_autoRefreshInterval, (_) {
      if (!mounted || !_isCurrentRoute) {
        return;
      }
      unawaited(
        ref.read(appProxyProvider.notifier).refreshProcesses(background: true),
      );
    });
  }

  void _stopAutoRefresh() {
    _refreshTimer?.cancel();
    _refreshTimer = null;
  }

  @override
  void didSettleRoute() {
    unawaited(_loadOnArrival());
  }

  Future<void> _loadOnArrival() async {
    await whenNothingAnimates(besides: 1);
    if (mounted) {
      _startAutoRefresh();
      await ref.read(appProxyProvider.notifier).refreshProcesses();
    }
  }

  Future<void> _handlePickExecutable() async {
    final isZh = Localizations.localeOf(context).languageCode == 'zh';
    final picked = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: const ['exe'],
    );
    final path = picked?.path?.trim();
    if (path == null || path.isEmpty || !mounted) {
      return;
    }
    try {
      final added = await ref
          .read(appProxyProvider.notifier)
          .addManualPath(path);
      if (!added && mounted) {
        dialogs.showBanner(
          isZh ? '该应用路径已在列表中' : 'Application path is already in the list',
        );
      }
    } on MessageException catch (error) {
      if (mounted) {
        dialogs.showBanner(error.message, level: BannerLevel.error);
      }
    }
  }

  void _handleEnableTun() {
    ref
        .read(patchClashConfigProvider.notifier)
        .update((state) => state.copyWith.tun(enable: true));
  }

  Future<void> _handleSetMode(
    AppProxyEntry entry,
    AppProxyMode? mode, {
    String? proxyGroup,
  }) async {
    final notifier = ref.read(appProxyProvider.notifier);
    try {
      if (mode == null) {
        await notifier.clearAppRule(entry.executablePath);
        return;
      }
      await notifier.setAppMode(
        executablePath: entry.executablePath,
        mode: mode,
        proxyGroup: proxyGroup,
      );
    } on MessageException catch (error) {
      if (mounted) {
        dialogs.showBanner(error.message, level: BannerLevel.error);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isZh = Localizations.localeOf(context).languageCode == 'zh';
    final state = ref.watch(appProxyProvider);
    final activeRules =
        ref.watch(appProxyActiveRulesProvider).value ?? const <Rule>[];
    final groups = ref.watch(groupsProvider);
    final availableGroups = [for (final group in groups) group.name];
    final tunEnabled = ref.watch(
      patchClashConfigProvider.select((config) => config.tun.enable),
    );

    final allEntries = mergeRunningAndConfiguredApps(
      runningProcesses: state.runningProcesses.value ?? const [],
      globalRules: activeRules,
      manualPaths: state.manualPaths,
      missingPaths: state.missingPaths,
    );
    final filteredEntries = _filterEntries(
      allEntries,
      query: state.searchQuery,
      filter: state.filter,
    );

    return Scaffold(
      title: isZh ? '应用代理' : 'App Proxy',
      searchState: AppBarSearchState(
        onSearch: (query) =>
            ref.read(appProxyProvider.notifier).setSearchQuery(query),
      ),
      actions: [
        IconButton(
          tooltip: isZh ? '浏览 EXE 添加应用' : 'Browse EXE',
          onPressed: _handlePickExecutable,
          icon: const GlyphIcon(AppGlyphs.addCircle),
        ),
        IconButton(
          tooltip: isZh ? '刷新进程' : 'Refresh processes',
          onPressed: () =>
              ref.read(appProxyProvider.notifier).refreshProcesses(),
          icon: const GlyphIcon(AppGlyphs.refresh),
        ),
      ],
      body: Builder(
        builder: (context) => Column(
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(
                16,
                context.contentTopPadding,
                16,
                8,
              ),
              child: Column(
                spacing: 8,
                children: [
                  _TunStatusBanner(
                    tunEnabled: tunEnabled,
                    isZh: isZh,
                    onEnableTun: _handleEnableTun,
                  ),
                  if (state.runningProcesses.hasError ||
                      state.lastRefreshFailed)
                    _ProcessErrorBanner(
                      isZh: isZh,
                      onRetry: () => ref
                          .read(appProxyProvider.notifier)
                          .refreshProcesses(),
                    ),
                  _FilterBar(
                    filter: state.filter,
                    totalCount: allEntries.length,
                    configuredCount: allEntries
                        .where((item) => item.isConfigured)
                        .length,
                    runningCount: allEntries
                        .where((item) => item.isRunning)
                        .length,
                    isZh: isZh,
                    onChanged: (filter) =>
                        ref.read(appProxyProvider.notifier).setFilter(filter),
                  ),
                ],
              ),
            ),
            Expanded(
              child: NullStatusSwitcher(
                isLoading:
                    state.runningProcesses.isLoading && allEntries.isEmpty,
                isEmpty: filteredEntries.isEmpty,
                isSearching: state.searchQuery.trim().isNotEmpty,
                nullStatus: NullStatus(
                  label: isZh
                      ? '暂无匹配应用，可点击右上角刷新进程或手动浏览 EXE'
                      : 'No matching apps. Refresh processes or browse an EXE.',
                  illustration: NullStatusIllustration.rules,
                ),
                child: PrismListView(
                  padding: EdgeInsets.fromLTRB(
                    16,
                    4,
                    16,
                    16 + context.bottomInset,
                  ),
                  itemCount: filteredEntries.length,
                  itemBuilder: (context, index) {
                    final entry = filteredEntries[index];
                    return ItemPositionProvider(
                      key: ValueKey(entry.normalizedPath),
                      position: ItemPosition.get(index, filteredEntries.length),
                      child: _AppProxyRow(
                        entry: entry,
                        availableGroups: availableGroups,
                        isZh: isZh,
                        onModeSelected: (mode, {proxyGroup}) => unawaited(
                          _handleSetMode(entry, mode, proxyGroup: proxyGroup),
                        ),
                        onRemoveManual: entry.isManual
                            ? () => unawaited(
                                ref
                                    .read(appProxyProvider.notifier)
                                    .removeManualPath(entry.executablePath),
                              )
                            : null,
                      ),
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  List<AppProxyEntry> _filterEntries(
    List<AppProxyEntry> entries, {
    required String query,
    required AppProxyFilter filter,
  }) {
    final normalizedQuery = query.trim().toLowerCase();
    return [
      for (final entry in entries)
        if (_matchesFilter(entry, filter) &&
            _matchesQuery(entry, normalizedQuery))
          entry,
    ];
  }

  bool _matchesFilter(AppProxyEntry entry, AppProxyFilter filter) {
    return switch (filter) {
      AppProxyFilter.all => true,
      AppProxyFilter.configured => entry.isConfigured,
      AppProxyFilter.running => entry.isRunning,
    };
  }

  bool _matchesQuery(AppProxyEntry entry, String query) {
    if (query.isEmpty) {
      return true;
    }
    if (entry.appName.toLowerCase().contains(query) ||
        entry.processName.toLowerCase().contains(query) ||
        entry.normalizedPath.contains(query)) {
      return true;
    }
    return entry.pids.any((pid) => pid.toString().contains(query));
  }
}

class _TunStatusBanner extends StatelessWidget {
  const _TunStatusBanner({
    required this.tunEnabled,
    required this.isZh,
    required this.onEnableTun,
  });

  final bool tunEnabled;
  final bool isZh;
  final VoidCallback onEnableTun;

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    final accent = tunEnabled ? colorScheme.primary : colorScheme.error;
    final message = tunEnabled
        ? (isZh
              ? 'TUN 模式已开启（规则作用于当前激活配置，PROCESS-PATH 规则优先于域名与默认规则；DIRECT 仍经 TUN/内核按直连策略出站）。'
              : 'TUN is enabled (rules apply to the active profile; PROCESS-PATH takes precedence over domain rules; DIRECT still routes via DIRECT).')
        : (isZh
              ? 'TUN 模式未开启：Windows 下 PROCESS-PATH 应用分流依赖 TUN 接管流量，未开启时规则不会对未走系统代理的应用生效。'
              : 'TUN is off: Windows PROCESS-PATH per-app routing requires TUN to capture app traffic.');

    return DecoratedBox(
      decoration: ShapeDecoration(
        color: accent.opacity15,
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: accent.opacity30),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(
          spacing: 12,
          children: [
            GlyphIcon(
              tunEnabled ? AppGlyphs.checkCircle : AppGlyphs.warning,
              size: 20,
              color: accent,
            ),
            Expanded(
              child: Text(
                message,
                style: AppTextStyle.footnote
                    .of(context)
                    .copyWith(color: colorScheme.onSurface),
              ),
            ),
            if (!tunEnabled)
              TonalButton(
                size: TonalButtonSize.compact,
                label: isZh ? '开启 TUN' : 'Enable TUN',
                onPressed: onEnableTun,
              ),
          ],
        ),
      ),
    );
  }
}

class _ProcessErrorBanner extends StatelessWidget {
  const _ProcessErrorBanner({required this.isZh, required this.onRetry});

  final bool isZh;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: colorScheme.error.opacity15,
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: colorScheme.error.opacity30),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        child: Row(
          spacing: 12,
          children: [
            GlyphIcon(AppGlyphs.error, size: 18, color: colorScheme.error),
            Expanded(
              child: Text(
                isZh
                    ? '获取运行中进程失败，仍可管理已保存或手动添加的应用。'
                    : 'Failed to enumerate running processes. Saved apps remain editable.',
                style: AppTextStyle.footnote
                    .of(context)
                    .copyWith(color: colorScheme.onSurface),
              ),
            ),
            TonalButton(
              size: TonalButtonSize.compact,
              label: isZh ? '重试' : 'Retry',
              onPressed: onRetry,
            ),
          ],
        ),
      ),
    );
  }
}

class _FilterBar extends StatelessWidget {
  const _FilterBar({
    required this.filter,
    required this.totalCount,
    required this.configuredCount,
    required this.runningCount,
    required this.isZh,
    required this.onChanged,
  });

  final AppProxyFilter filter;
  final int totalCount;
  final int configuredCount;
  final int runningCount;
  final bool isZh;
  final ValueChanged<AppProxyFilter> onChanged;

  @override
  Widget build(BuildContext context) {
    return Row(
      spacing: 8,
      children: [
        _FilterChipButton(
          label: isZh ? '全部 ($totalCount)' : 'All ($totalCount)',
          selected: filter == AppProxyFilter.all,
          onTap: () => onChanged(AppProxyFilter.all),
        ),
        _FilterChipButton(
          label: isZh
              ? '已配置 ($configuredCount)'
              : 'Configured ($configuredCount)',
          selected: filter == AppProxyFilter.configured,
          onTap: () => onChanged(AppProxyFilter.configured),
        ),
        _FilterChipButton(
          label: isZh ? '运行中 ($runningCount)' : 'Running ($runningCount)',
          selected: filter == AppProxyFilter.running,
          onTap: () => onChanged(AppProxyFilter.running),
        ),
      ],
    );
  }
}

class _FilterChipButton extends StatelessWidget {
  const _FilterChipButton({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    final bg = selected ? colorScheme.primary.opacity15 : colorScheme.surface;
    final fg = selected ? colorScheme.primary : colorScheme.onSurfaceVariant;
    return GestureDetector(
      onTap: onTap,
      child: DecoratedBox(
        decoration: ShapeDecoration(color: bg, shape: AppShape.full),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Text(
            label,
            style: AppTextStyle.caption1
                .of(context, emphasized: selected)
                .copyWith(color: fg),
          ),
        ),
      ),
    );
  }
}

class _AppProxyRow extends StatelessWidget {
  const _AppProxyRow({
    required this.entry,
    required this.availableGroups,
    required this.isZh,
    required this.onModeSelected,
    this.onRemoveManual,
  });

  final AppProxyEntry entry;
  final List<String> availableGroups;
  final bool isZh;
  final void Function(AppProxyMode? mode, {String? proxyGroup}) onModeSelected;
  final VoidCallback? onRemoveManual;

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    final validGroup = hasValidProxyGroup(entry, availableGroups);
    final statusText = entry.isRunning
        ? 'PID: ${entry.pidSummary}'
        : (isZh ? '未运行' : 'Not running');
    final modeLabel = _modeLabel(entry, validGroup);
    final modeColor = switch (entry.mode) {
      AppProxyMode.proxy =>
        validGroup ? colorScheme.primary : colorScheme.error,
      AppProxyMode.direct => colorScheme.secondary,
      AppProxyMode.block => colorScheme.error,
      null => colorScheme.onSurfaceVariant,
    };

    return ListItem(
      leading: PackageIcon(packageName: entry.executablePath, size: 40),
      title: Row(
        spacing: 8,
        children: [
          Flexible(
            child: Text(
              entry.appName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          TonalChip(
            label: statusText,
            color: entry.isRunning
                ? colorScheme.primary.opacity15
                : colorScheme.surfaceContainerHighest,
            foregroundColor: entry.isRunning
                ? colorScheme.primary
                : colorScheme.onSurfaceVariant,
          ),
          if (!entry.pathExists)
            TonalChip(
              label: isZh ? '路径不存在' : 'Missing',
              color: colorScheme.error.opacity15,
              foregroundColor: colorScheme.error,
            ),
        ],
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 2,
        children: [
          Text(
            entry.processName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppTextStyle.caption1
                .of(context)
                .copyWith(color: colorScheme.onSurfaceVariant),
          ),
          Text(
            entry.executablePath,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppTextStyle.caption2
                .of(context)
                .copyWith(color: colorScheme.onSurfaceVariant),
          ),
        ],
      ),
      trailing: PopupAnchor(
        targetBuilder: (open) => GestureDetector(
          onTap: open,
          child: TonalChip(
            label: modeLabel,
            color: modeColor.opacity15,
            foregroundColor: modeColor,
          ),
        ),
        popupBuilder: (_) => PopupMenu(
          items: [
            PopupMenuItem(
              label: isZh ? '默认（清除规则）' : 'Default (Clear rule)',
              checked: entry.mode == null,
              onPressed: () => onModeSelected(null),
            ),
            PopupMenuItem(
              label: 'DIRECT',
              checked: entry.mode == AppProxyMode.direct,
              onPressed: () => onModeSelected(AppProxyMode.direct),
            ),
            PopupMenuItem(
              label: 'BLOCK (REJECT)',
              checked: entry.mode == AppProxyMode.block,
              onPressed: () => onModeSelected(AppProxyMode.block),
            ),
            if (availableGroups.isEmpty)
              PopupMenuItem(
                label: isZh ? 'PROXY（无可用代理组）' : 'PROXY (No active group)',
                onPressed: () => onModeSelected(AppProxyMode.proxy),
              )
            else
              for (final group in availableGroups)
                PopupMenuItem(
                  label: 'PROXY · $group',
                  checked:
                      entry.mode == AppProxyMode.proxy &&
                      entry.targetGroup == group,
                  section: group == availableGroups.first
                      ? PopupMenuSection(title: isZh ? '选择代理组' : 'Proxy Group')
                      : null,
                  onPressed: () =>
                      onModeSelected(AppProxyMode.proxy, proxyGroup: group),
                ),
            if (onRemoveManual != null)
              PopupMenuItem(
                glyph: AppGlyphs.delete,
                label: isZh ? '从手动列表移除' : 'Remove manual entry',
                section: PopupMenuSection(
                  title: isZh ? '手动添加记录' : 'Manual Entry',
                ),
                onPressed: onRemoveManual,
              ),
          ],
        ),
      ),
    );
  }

  String _modeLabel(AppProxyEntry entry, bool validGroup) {
    return switch (entry.mode) {
      AppProxyMode.proxy =>
        validGroup
            ? 'PROXY · ${entry.targetGroup}'
            : (isZh
                  ? '无效组: ${entry.targetGroup ?? ''}'
                  : 'Invalid: ${entry.targetGroup ?? ''}'),
      AppProxyMode.direct => 'DIRECT',
      AppProxyMode.block => 'BLOCK',
      null => isZh ? '默认' : 'Default',
    };
  }
}
