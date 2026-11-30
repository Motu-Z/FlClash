import 'dart:async';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:rust_api/rust_api.dart'
    show RunningProcessInfo, listRunningProcesses;

import 'app_proxy_models.dart';
import 'app_proxy_rules.dart';

typedef RunningProcessesFetcher = Future<List<RunningProcessInfo>> Function();
typedef ManualPathsReader = Future<List<String>> Function();
typedef ManualPathsWriter = Future<void> Function(List<String> paths);
typedef PathExistsChecker = Future<bool> Function(String path);

class AppProxyState {
  const AppProxyState({
    this.runningProcesses =
        const AsyncValue<List<RunningProcessInfo>>.loading(),
    this.manualPaths = const <String>[],
    this.missingPaths = const <String>{},
    this.searchQuery = '',
    this.filter = AppProxyFilter.all,
    this.lastRefreshFailed = false,
  });

  final AsyncValue<List<RunningProcessInfo>> runningProcesses;
  final List<String> manualPaths;
  final Set<String> missingPaths;
  final String searchQuery;
  final AppProxyFilter filter;
  final bool lastRefreshFailed;

  AppProxyState copyWith({
    AsyncValue<List<RunningProcessInfo>>? runningProcesses,
    List<String>? manualPaths,
    Set<String>? missingPaths,
    String? searchQuery,
    AppProxyFilter? filter,
    bool? lastRefreshFailed,
  }) {
    return AppProxyState(
      runningProcesses: runningProcesses ?? this.runningProcesses,
      manualPaths: manualPaths ?? this.manualPaths,
      missingPaths: missingPaths ?? this.missingPaths,
      searchQuery: searchQuery ?? this.searchQuery,
      filter: filter ?? this.filter,
      lastRefreshFailed: lastRefreshFailed ?? this.lastRefreshFailed,
    );
  }
}

final appProxyActiveRulesProvider = Provider<AsyncValue<List<Rule>>>((ref) {
  final profile = ref.watch(currentProfileProvider);
  if (profile != null && profile.type == ProfileType.custom) {
    return ref.watch(profileRulesProvider(profile.id));
  }
  return ref.watch(globalRulesProvider);
});

class AppProxyNotifier extends Notifier<AppProxyState> {
  @visibleForTesting
  static RunningProcessesFetcher processFetcher = listRunningProcesses;

  @visibleForTesting
  static ManualPathsReader readManualPaths =
      preferences.getWindowsAppProxyPaths;

  @visibleForTesting
  static ManualPathsWriter writeManualPaths =
      preferences.saveWindowsAppProxyPaths;

  @visibleForTesting
  static PathExistsChecker checkPathExists = (path) => File(path).exists();

  Future<void> _manualQueue = Future<void>.value();
  Future<void> _ruleQueue = Future<void>.value();
  bool _manualLoaded = false;
  int _verifyGeneration = 0;
  Future<void>? _inFlightRefresh;

  @override
  AppProxyState build() {
    _manualQueue = Future<void>.value();
    _ruleQueue = Future<void>.value();
    _manualLoaded = false;
    _verifyGeneration = 0;
    _inFlightRefresh = null;
    ref.listen(appProxyActiveRulesProvider, (_, _) {});
    unawaited(loadPersistedApps());
    return const AppProxyState();
  }

  Future<T> _enqueueManualOp<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _manualQueue = _manualQueue.then((_) async {
      try {
        completer.complete(await action());
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }

  Future<T> _enqueueRuleOp<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _ruleQueue = _ruleQueue.then((_) async {
      try {
        completer.complete(await action());
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }

  Future<void> _ensureManualLoaded() async {
    if (_manualLoaded) {
      return;
    }
    final stored = deduplicateWindowsPaths(await readManualPaths());
    _manualLoaded = true;
    if (!ref.mounted) {
      return;
    }
    state = state.copyWith(manualPaths: stored);
  }

  Future<void> loadPersistedApps() {
    return _enqueueManualOp(() async {
      await _ensureManualLoaded();
      if (ref.mounted) {
        await verifyOfflinePaths();
      }
    });
  }

  Future<void> refreshProcesses({bool background = false}) {
    final inFlight = _inFlightRefresh;
    if (inFlight != null) {
      return background ? Future<void>.value() : inFlight;
    }
    final future = _runRefresh(background: background);
    _inFlightRefresh = future;
    future.whenComplete(() {
      if (identical(_inFlightRefresh, future)) {
        _inFlightRefresh = null;
      }
    });
    return future;
  }

  Future<void> _runRefresh({required bool background}) async {
    if (!background && !state.runningProcesses.hasValue) {
      state = state.copyWith(
        runningProcesses: const AsyncValue<List<RunningProcessInfo>>.loading(),
        lastRefreshFailed: false,
      );
    }
    try {
      final list = await processFetcher();
      if (!ref.mounted) {
        return;
      }
      state = state.copyWith(
        runningProcesses: AsyncValue<List<RunningProcessInfo>>.data(list),
        lastRefreshFailed: false,
      );
      await verifyOfflinePaths();
    } catch (error, stackTrace) {
      if (!ref.mounted) {
        return;
      }
      if (state.runningProcesses.hasValue) {
        state = state.copyWith(lastRefreshFailed: true);
      } else {
        state = state.copyWith(
          runningProcesses: AsyncValue<List<RunningProcessInfo>>.error(
            error,
            stackTrace,
          ),
          lastRefreshFailed: true,
        );
      }
    }
  }

  Future<void> verifyOfflinePaths() async {
    final generation = ++_verifyGeneration;
    final runningSet = {
      for (final proc
          in state.runningProcesses.value ?? const <RunningProcessInfo>[])
        normalizeWindowsExecutablePath(proc.executablePath),
    };
    final activeRules =
        ref.read(appProxyActiveRulesProvider).value ?? const <Rule>[];
    final candidates = <String, String>{};
    for (final path in state.manualPaths) {
      final key = normalizeWindowsExecutablePath(path);
      if (!runningSet.contains(key)) {
        candidates.putIfAbsent(key, () => path);
      }
    }
    for (final rule in activeRules) {
      if (rule.ruleAction != RuleAction.PROCESS_PATH) {
        continue;
      }
      final content = rule.content?.trim() ?? '';
      if (content.isEmpty) {
        continue;
      }
      final key = normalizeWindowsExecutablePath(content);
      if (!runningSet.contains(key)) {
        candidates.putIfAbsent(key, () => content);
      }
    }

    final missing = <String>{};
    for (final MapEntry(:key, :value) in candidates.entries) {
      if (!await checkPathExists(value)) {
        missing.add(key);
      }
    }
    if (!ref.mounted || generation != _verifyGeneration) {
      return;
    }
    state = state.copyWith(missingPaths: missing);
  }

  void setSearchQuery(String query) {
    state = state.copyWith(searchQuery: query);
  }

  void setFilter(AppProxyFilter filter) {
    state = state.copyWith(filter: filter);
  }

  Future<bool> addManualPath(String path) {
    final trimmed = path.trim();
    if (trimmed.isEmpty) {
      return Future.value(false);
    }
    return _enqueueManualOp(() async {
      await _ensureManualLoaded();
      if (!ref.mounted) {
        return false;
      }
      final normalized = normalizeWindowsExecutablePath(trimmed);
      final alreadyExists = state.manualPaths.any(
        (item) => normalizeWindowsExecutablePath(item) == normalized,
      );
      if (alreadyExists) {
        return false;
      }
      final next = deduplicateWindowsPaths([...state.manualPaths, trimmed]);
      state = state.copyWith(manualPaths: next);
      await writeManualPaths(next);
      if (ref.mounted) {
        await verifyOfflinePaths();
      }
      return true;
    });
  }

  Future<void> removeManualPath(String path) {
    final normalized = normalizeWindowsExecutablePath(path);
    return _enqueueManualOp(() async {
      await _ensureManualLoaded();
      if (!ref.mounted) {
        return;
      }
      final next = [
        for (final item in state.manualPaths)
          if (normalizeWindowsExecutablePath(item) != normalized) item,
      ];
      state = state.copyWith(manualPaths: next);
      await writeManualPaths(next);
    });
  }

  int? _customProfileId() {
    final profile = ref.read(currentProfileProvider);
    if (profile != null && profile.type == ProfileType.custom) {
      return profile.id;
    }
    return null;
  }

  void _notifyCustomProfileRulesChanged() {
    if (ref.exists(setupActionProvider)) {
      ref
          .read(setupActionProvider.notifier)
          .applyProfileDebounce(silence: true);
    }
  }

  Future<void> setAppMode({
    required String executablePath,
    required AppProxyMode mode,
    String? proxyGroup,
  }) {
    return _enqueueRuleOp(() async {
      if (!ref.mounted) {
        return;
      }
      final availableGroups = ref
          .read(groupsProvider)
          .map((group) => group.name)
          .toList();
      final customId = _customProfileId();
      final currentRules = customId != null
          ? await ref.read(profileRulesProvider(customId).future)
          : await ref.read(globalRulesProvider.future);
      if (!ref.mounted) {
        return;
      }
      final (:updatedRule, :duplicateIds) = prepareAppRuleUpsert(
        currentRules: currentRules,
        executablePath: executablePath,
        mode: mode,
        proxyGroup: proxyGroup,
        availableGroups: availableGroups,
      );
      if (customId != null) {
        final notifier = ref.read(profileRulesProvider(customId).notifier);
        if (duplicateIds.isNotEmpty) {
          notifier.delAll(duplicateIds);
        }
        notifier.put(updatedRule);
        _notifyCustomProfileRulesChanged();
        return;
      }
      final notifier = ref.read(globalRulesProvider.notifier);
      if (duplicateIds.isNotEmpty) {
        notifier.delAll(duplicateIds);
      }
      notifier.put(updatedRule);
    });
  }

  Future<void> clearAppRule(String executablePath) {
    return _enqueueRuleOp(() async {
      if (!ref.mounted) {
        return;
      }
      final customId = _customProfileId();
      final currentRules = customId != null
          ? await ref.read(profileRulesProvider(customId).future)
          : await ref.read(globalRulesProvider.future);
      if (!ref.mounted) {
        return;
      }
      final ids = findAppRuleIds(
        currentRules: currentRules,
        executablePath: executablePath,
      );
      if (ids.isEmpty) {
        return;
      }
      if (customId != null) {
        ref.read(profileRulesProvider(customId).notifier).delAll(ids);
        _notifyCustomProfileRulesChanged();
        return;
      }
      ref.read(globalRulesProvider.notifier).delAll(ids);
    });
  }
}

final appProxyProvider = NotifierProvider<AppProxyNotifier, AppProxyState>(
  AppProxyNotifier.new,
);
