import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';

import 'app_proxy_models.dart';

({String target, bool customExit}) resolveAppRuleSelection({
  required AppProxyMode mode,
  String? proxyGroup,
  bool followActiveExit = false,
  required List<String> availableGroups,
}) {
  switch (mode) {
    case AppProxyMode.direct:
      return (target: RuleTarget.DIRECT.value, customExit: false);
    case AppProxyMode.block:
      return (target: RuleTarget.REJECT.value, customExit: false);
    case AppProxyMode.proxy:
      if (followActiveExit) {
        return (target: appProxyLogicalExitTarget, customExit: true);
      }
      final selected = proxyGroup?.trim();
      if (availableGroups.isEmpty) {
        throw MessageException(currentAppLocalizations.appProxyNoGroups);
      }
      if (selected != null &&
          selected.isNotEmpty &&
          availableGroups.contains(selected)) {
        return (target: selected, customExit: false);
      }
      if (selected != null && selected.isNotEmpty) {
        throw MessageException(
          currentAppLocalizations.appProxyGroupMissing(selected),
        );
      }
      return (target: availableGroups.first, customExit: false);
  }
}

String resolveAppRuleTarget({
  required AppProxyMode mode,
  String? proxyGroup,
  bool followActiveExit = false,
  required List<String> availableGroups,
}) {
  return resolveAppRuleSelection(
    mode: mode,
    proxyGroup: proxyGroup,
    followActiveExit: followActiveExit,
    availableGroups: availableGroups,
  ).target;
}

Rule buildAppProxyRule({
  int? existingId,
  String? existingOrder,
  required String executablePath,
  required AppProxyMode mode,
  String? proxyGroup,
  bool followActiveExit = false,
  required List<String> availableGroups,
}) {
  final cleanedPath = executablePath.trim();
  if (cleanedPath.isEmpty) {
    throw MessageException(currentAppLocalizations.appProxyPathEmpty);
  }
  if (cleanedPath.contains(',')) {
    throw MessageException(currentAppLocalizations.appProxyPathHasComma);
  }
  final selection = resolveAppRuleSelection(
    mode: mode,
    proxyGroup: proxyGroup,
    followActiveExit: followActiveExit,
    availableGroups: availableGroups,
  );
  return Rule(
    id: existingId ?? snowflake.id,
    ruleAction: RuleAction.PROCESS_PATH,
    content: cleanedPath,
    ruleTarget: selection.target,
    customExit: selection.customExit,
    order: existingOrder,
  );
}

({Rule updatedRule, List<int> duplicateIds}) prepareAppRuleUpsert({
  required List<Rule> currentRules,
  required String executablePath,
  required AppProxyMode mode,
  String? proxyGroup,
  bool followActiveExit = false,
  required List<String> availableGroups,
}) {
  final normalizedTarget = normalizeWindowsExecutablePath(executablePath);
  final matching = <Rule>[
    for (final rule in currentRules)
      if (rule.ruleAction == RuleAction.PROCESS_PATH &&
          normalizeWindowsExecutablePath(rule.content ?? '') ==
              normalizedTarget)
        rule,
  ];
  final primary = matching.firstOrNull;
  final duplicateIds = [for (final rule in matching.skip(1)) rule.id];
  final updatedRule = buildAppProxyRule(
    existingId: primary?.id,
    existingOrder: primary?.order,
    executablePath: executablePath,
    mode: mode,
    proxyGroup: proxyGroup,
    followActiveExit: followActiveExit,
    availableGroups: availableGroups,
  );
  return (updatedRule: updatedRule, duplicateIds: duplicateIds);
}

List<int> findAppRuleIds({
  required List<Rule> currentRules,
  required String executablePath,
}) {
  final normalizedTarget = normalizeWindowsExecutablePath(executablePath);
  return [
    for (final rule in currentRules)
      if (rule.ruleAction == RuleAction.PROCESS_PATH &&
          normalizeWindowsExecutablePath(rule.content ?? '') ==
              normalizedTarget)
        rule.id,
  ];
}

bool hasValidProxyGroup(AppProxyEntry entry, List<String> availableGroups) {
  if (entry.mode != AppProxyMode.proxy) {
    return true;
  }
  if (entry.isLogicalExit) {
    return true;
  }
  final group = entry.targetGroup;
  return group != null && group.isNotEmpty && availableGroups.contains(group);
}
