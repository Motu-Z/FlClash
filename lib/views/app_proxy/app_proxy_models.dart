import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:rust_api/rust_api.dart' show RunningProcessInfo;

const appProxyLogicalExitTarget = 'MATCH';

enum AppProxyMode { proxy, direct, block }

enum AppProxyFilter { all, configured, running }

class AppProxyEntry {
  const AppProxyEntry({
    required this.executablePath,
    required this.normalizedPath,
    required this.appName,
    required this.processName,
    required this.pids,
    this.mode,
    this.targetGroup,
    this.isLogicalExit = false,
    this.ruleId,
    this.isManual = false,
    this.pathExists = true,
  });

  final String executablePath;
  final String normalizedPath;
  final String appName;
  final String processName;
  final List<int> pids;
  final AppProxyMode? mode;
  final String? targetGroup;
  final bool isLogicalExit;
  final int? ruleId;
  final bool isManual;
  final bool pathExists;

  bool get isRunning => pids.isNotEmpty;

  bool get isConfigured => mode != null;

  String get pidSummary {
    if (pids.isEmpty) {
      return '';
    }
    if (pids.length <= 3) {
      return pids.join(', ');
    }
    return '${pids.take(3).join(', ')} (+${pids.length - 3})';
  }
}

String normalizeWindowsExecutablePath(String path) {
  var value = path.trim();
  if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
    value = value.substring(1, value.length - 1).trim();
  }
  return value.replaceAll('/', r'\').toLowerCase();
}

List<String> deduplicateWindowsPaths(Iterable<String> paths) {
  final seen = <String>{};
  final result = <String>[];
  for (final raw in paths) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      continue;
    }
    final normalized = normalizeWindowsExecutablePath(trimmed);
    if (seen.add(normalized)) {
      result.add(trimmed);
    }
  }
  return result;
}

String executableFileName(String path) {
  final cleaned = path.trim().replaceAll('/', r'\');
  if (cleaned.isEmpty) {
    return '';
  }
  final index = cleaned.lastIndexOf(r'\');
  return index >= 0 ? cleaned.substring(index + 1) : cleaned;
}

String deriveAppDisplayName(String executablePath, {String? processName}) {
  final fileName = executableFileName(executablePath);
  final candidate = fileName.isNotEmpty
      ? fileName
      : (processName?.trim() ?? '');
  if (candidate.toLowerCase().endsWith('.exe') && candidate.length > 4) {
    return candidate.substring(0, candidate.length - 4);
  }
  return candidate.isNotEmpty ? candidate : executablePath;
}

AppProxyMode? appProxyModeFromTarget(
  String? target, {
  bool customExit = false,
}) {
  final value = target?.trim();
  if (customExit && (value == null || value.isEmpty)) {
    return AppProxyMode.proxy;
  }
  if (value == null || value.isEmpty) {
    return null;
  }
  if (!customExit && value == RuleTarget.DIRECT.value) {
    return AppProxyMode.direct;
  }
  if (!customExit &&
      (value == RuleTarget.REJECT.value ||
          value == RuleTarget.REJECT_DROP.value)) {
    return AppProxyMode.block;
  }
  return AppProxyMode.proxy;
}

bool isLogicalExitAppProxyRule(Rule? rule) {
  if (rule == null || !rule.customExit) {
    return false;
  }
  final target = rule.ruleTarget?.trim() ?? '';
  return target.isEmpty || target == appProxyLogicalExitTarget;
}

List<AppProxyEntry> mergeRunningAndConfiguredApps({
  required List<RunningProcessInfo> runningProcesses,
  required List<Rule> globalRules,
  Iterable<String> manualPaths = const <String>[],
  Set<String> missingPaths = const <String>{},
}) {
  final configuredByPath = <String, Rule>{};
  for (final rule in globalRules) {
    if (rule.ruleAction != RuleAction.PROCESS_PATH) {
      continue;
    }
    final content = rule.content?.trim() ?? '';
    if (content.isEmpty) {
      continue;
    }
    final normalized = normalizeWindowsExecutablePath(content);
    configuredByPath.putIfAbsent(normalized, () => rule);
  }

  final manualByPath = <String, String>{};
  for (final manual in manualPaths) {
    final trimmed = manual.trim();
    if (trimmed.isEmpty) {
      continue;
    }
    manualByPath.putIfAbsent(
      normalizeWindowsExecutablePath(trimmed),
      () => trimmed,
    );
  }

  final runningGroups = <String, _RunningAccumulator>{};
  for (final proc in runningProcesses) {
    final path = proc.executablePath.trim();
    if (path.isEmpty) {
      continue;
    }
    final normalized = normalizeWindowsExecutablePath(path);
    final acc = runningGroups.putIfAbsent(
      normalized,
      () => _RunningAccumulator(
        executablePath: path,
        processName: proc.name.trim().isNotEmpty
            ? proc.name.trim()
            : executableFileName(path),
      ),
    );
    if (proc.pid > 0) {
      acc.pids.add(proc.pid);
    }
  }

  final entriesByPath = <String, AppProxyEntry>{};

  for (final MapEntry(:key, :value) in runningGroups.entries) {
    final rule = configuredByPath[key];
    final sortedPids = value.pids.toList()..sort();
    final mode = appProxyModeFromTarget(
      rule?.ruleTarget,
      customExit: rule?.customExit ?? false,
    );
    final logicalExit =
        mode == AppProxyMode.proxy && isLogicalExitAppProxyRule(rule);
    entriesByPath[key] = AppProxyEntry(
      executablePath: value.executablePath,
      normalizedPath: key,
      appName: deriveAppDisplayName(
        value.executablePath,
        processName: value.processName,
      ),
      processName: value.processName,
      pids: sortedPids,
      mode: mode,
      targetGroup: logicalExit
          ? null
          : (mode == AppProxyMode.proxy ? rule?.ruleTarget?.trim() : null),
      isLogicalExit: logicalExit,
      ruleId: rule?.id,
      isManual: manualByPath.containsKey(key),
      pathExists: true,
    );
  }

  for (final MapEntry(:key, :value) in configuredByPath.entries) {
    if (entriesByPath.containsKey(key)) {
      continue;
    }
    final path = value.content!.trim();
    final processName = executableFileName(path);
    final mode = appProxyModeFromTarget(
      value.ruleTarget,
      customExit: value.customExit,
    );
    final logicalExit =
        mode == AppProxyMode.proxy && isLogicalExitAppProxyRule(value);
    entriesByPath[key] = AppProxyEntry(
      executablePath: path,
      normalizedPath: key,
      appName: deriveAppDisplayName(path, processName: processName),
      processName: processName,
      pids: const <int>[],
      mode: mode,
      targetGroup: logicalExit
          ? null
          : (mode == AppProxyMode.proxy ? value.ruleTarget?.trim() : null),
      isLogicalExit: logicalExit,
      ruleId: value.id,
      isManual: manualByPath.containsKey(key),
      pathExists: !missingPaths.contains(key),
    );
  }

  for (final MapEntry(:key, :value) in manualByPath.entries) {
    if (entriesByPath.containsKey(key)) {
      continue;
    }
    final processName = executableFileName(value);
    entriesByPath[key] = AppProxyEntry(
      executablePath: value,
      normalizedPath: key,
      appName: deriveAppDisplayName(value, processName: processName),
      processName: processName,
      pids: const <int>[],
      isManual: true,
      pathExists: !missingPaths.contains(key),
    );
  }

  final entries = entriesByPath.values.toList();
  entries.sort((a, b) {
    if (a.isConfigured != b.isConfigured) {
      return a.isConfigured ? -1 : 1;
    }
    if (a.isManual != b.isManual) {
      return a.isManual ? -1 : 1;
    }
    if (a.isRunning != b.isRunning) {
      return a.isRunning ? -1 : 1;
    }
    final nameCmp = a.appName.toLowerCase().compareTo(b.appName.toLowerCase());
    if (nameCmp != 0) {
      return nameCmp;
    }
    return a.normalizedPath.compareTo(b.normalizedPath);
  });
  return entries;
}

class _RunningAccumulator {
  _RunningAccumulator({
    required this.executablePath,
    required this.processName,
  });

  final String executablePath;
  final String processName;
  final Set<int> pids = <int>{};
}
