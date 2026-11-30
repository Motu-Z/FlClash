import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';

import 'app_proxy_models.dart';

String resolveAppRuleTarget({
  required AppProxyMode mode,
  String? proxyGroup,
  required List<String> availableGroups,
}) {
  switch (mode) {
    case AppProxyMode.direct:
      return RuleTarget.DIRECT.value;
    case AppProxyMode.block:
      return RuleTarget.REJECT.value;
    case AppProxyMode.proxy:
      final selected = proxyGroup?.trim();
      if (availableGroups.isEmpty) {
        throw const MessageException('当前配置没有可用的代理组，请先加载或切换有效订阅');
      }
      if (selected != null &&
          selected.isNotEmpty &&
          availableGroups.contains(selected)) {
        return selected;
      }
      if (selected != null && selected.isNotEmpty) {
        throw MessageException('代理组 "$selected" 在当前配置中不存在');
      }
      return availableGroups.first;
  }
}

Rule buildAppProxyRule({
  int? existingId,
  String? existingOrder,
  required String executablePath,
  required AppProxyMode mode,
  String? proxyGroup,
  required List<String> availableGroups,
}) {
  final cleanedPath = executablePath.trim();
  if (cleanedPath.isEmpty) {
    throw const MessageException('应用路径不能为空');
  }
  if (cleanedPath.contains(',')) {
    throw const MessageException('应用路径不能包含英文逗号 (,)，无法生成有效的 PROCESS-PATH 规则');
  }
  final target = resolveAppRuleTarget(
    mode: mode,
    proxyGroup: proxyGroup,
    availableGroups: availableGroups,
  );
  return Rule(
    id: existingId ?? snowflake.id,
    ruleAction: RuleAction.PROCESS_PATH,
    content: cleanedPath,
    ruleTarget: target,
    order: existingOrder,
  );
}

({Rule updatedRule, List<int> duplicateIds}) prepareAppRuleUpsert({
  required List<Rule> currentRules,
  required String executablePath,
  required AppProxyMode mode,
  String? proxyGroup,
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
  final group = entry.targetGroup;
  return group != null && group.isNotEmpty && availableGroups.contains(group);
}
