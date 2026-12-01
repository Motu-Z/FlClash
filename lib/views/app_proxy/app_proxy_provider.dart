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

import 'app_proxy_migration.dart';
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
    this.migrationReport = const AppProxyMigrationReport.empty(),
  });

  final AsyncValue<List<RunningProcessInfo>> runningProcesses;
  final List<String> manualPaths;
  final Set<String> missingPaths;
  final String searchQuery;
  final AppProxyFilter filter;
  final bool lastRefreshFailed;
  final AppProxyMigrationReport migrationReport;

  AppProxyState copyWith({
    AsyncValue<List<RunningProcessInfo>>? runningProcesses,
    List<String>? manualPaths,
    Set<String>? missingPaths,
    String? searchQuery,
    AppProxyFilter? filter,
    bool? lastRefreshFailed,
    AppProxyMigrationReport? migrationReport,
  }) {
    return AppProxyState(
      runningProcesses: runningProcesses ?? this.runningProcesses,
      manualPaths: manualPaths ?? this.manualPaths,
      missingPaths: missingPaths ?? this.missingPaths,
      searchQuery: searchQuery ?? this.searchQuery,
      filter: filter ?? this.filter,
      lastRefreshFailed: lastRefreshFailed ?? this.lastRefreshFailed,
      migrationReport: migrationReport ?? this.migrationReport,
    );
  }
}

final appProxyActiveRulesProvider = Provider<AsyncValue<List<Rule>>>((ref) {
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
    _initialMigration = migrateLegacyCustomRules();
    unawaited(_initialMigration!);
    return const AppProxyState();
  }

  Future<AppProxyMigrationReport>? _initialMigration;

  /// The migration every build runs, so a test can await the first pass
  /// instead of racing it with a second, already-idempotent one.
  @visibleForTesting
  Future<AppProxyMigrationReport> get initialMigration =>
      _initialMigration ?? Future.value(const AppProxyMigrationReport.empty());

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

  /// Reads a profile's rules while keeping its auto-disposed provider alive.
  ///
  /// `profileRulesProvider` is auto-disposed and nothing else in the app keeps
  /// a given profile's rules open, so a bare `.future` read releases the
  /// provider while it is still loading and the read fails with
  /// "disposed during loading state".
  Future<List<Rule>> _readProfileRules(int profileId) async {
    final keepAlive = ref.listen(profileRulesProvider(profileId), (_, _) {});
    try {
      return await ref.read(profileRulesProvider(profileId).future);
    } finally {
      keepAlive.close();
    }
  }

  Future<AppProxyMigrationReport> migrateLegacyCustomRules() {
    return _enqueueRuleOp(() async {
      if (!ref.mounted) {
        return const AppProxyMigrationReport.empty();
      }
      final profiles = ref.read(profilesProvider);
      final customProfiles = [
        for (final profile in profiles)
          if (profile.type == ProfileType.custom) profile,
      ];
      if (customProfiles.isEmpty) {
        return const AppProxyMigrationReport.empty();
      }

      final globalRules = await ref.read(globalRulesProvider.future);
      final customRulesMap = <int, ({String label, List<Rule> rules})>{};
      for (final profile in customProfiles) {
        if (!ref.mounted) {
          return const AppProxyMigrationReport.empty();
        }
        final rules = await _readProfileRules(profile.id);
        customRulesMap[profile.id] = (label: profile.label, rules: rules);
      }
      if (!ref.mounted) {
        return const AppProxyMigrationReport.empty();
      }

      final plan = planAppProxyCustomMigration(
        globalRules: globalRules,
        customProfileRules: customRulesMap,
      );

      if (plan.rulesToPutGlobal.isNotEmpty) {
        final globalNotifier = ref.read(globalRulesProvider.notifier);
        for (final rule in plan.rulesToPutGlobal) {
          globalNotifier.put(rule);
        }
      }

      for (final MapEntry(key: profileId, value: ruleIds)
          in plan.privateRuleIdsToDeleteByProfile.entries) {
        if (ruleIds.isNotEmpty) {
          ref.read(profileRulesProvider(profileId).notifier).delAll(ruleIds);
        }
      }

      if (plan.report.hasChanges) {
        final activeId = ref.read(currentProfileIdProvider);
        if (activeId != null &&
            plan.privateRuleIdsToDeleteByProfile.containsKey(activeId)) {
          _notifyRulesChanged();
        }
      }

      if (ref.mounted) {
        state = state.copyWith(migrationReport: plan.report);
      }
      return plan.report;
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

  void _notifyRulesChanged() {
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
    bool followActiveExit = false,
  }) {
    return _enqueueRuleOp(() async {
      if (!ref.mounted) {
        return;
      }
      final availableGroups = ref
          .read(groupsProvider)
          .map((group) => group.name)
          .toList();
      final currentRules = await ref.read(globalRulesProvider.future);
      if (!ref.mounted) {
        return;
      }
      final (:updatedRule, :duplicateIds) = prepareAppRuleUpsert(
        currentRules: currentRules,
        executablePath: executablePath,
        mode: mode,
        proxyGroup: proxyGroup,
        followActiveExit: followActiveExit,
        availableGroups: availableGroups,
      );
      final notifier = ref.read(globalRulesProvider.notifier);
      if (duplicateIds.isNotEmpty) {
        notifier.delAll(duplicateIds);
      }
      notifier.put(updatedRule);
      _notifyRulesChanged();
    });
  }

  Future<void> clearAppRule(String executablePath) {
    return _enqueueRuleOp(() async {
      if (!ref.mounted) {
        return;
      }
      final currentRules = await ref.read(globalRulesProvider.future);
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
      ref.read(globalRulesProvider.notifier).delAll(ids);
      _notifyRulesChanged();
    });
  }
}

final appProxyProvider = NotifierProvider<AppProxyNotifier, AppProxyState>(
  AppProxyNotifier.new,
);
