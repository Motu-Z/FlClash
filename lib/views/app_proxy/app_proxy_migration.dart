import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';

import 'app_proxy_models.dart';

enum AppProxyMigrationClassification {
  appProxyExe,
  uncertainProcessPath,
  otherRule,
}

class UncertainLegacyProcessRule {
  const UncertainLegacyProcessRule({
    required this.profileId,
    required this.profileLabel,
    required this.rule,
  });

  final int profileId;
  final String profileLabel;
  final Rule rule;
}

class AppProxyMigrationReport {
  const AppProxyMigrationReport({
    this.migratedCount = 0,
    this.deduplicatedCount = 0,
    this.uncertainRules = const <UncertainLegacyProcessRule>[],
  });

  const AppProxyMigrationReport.empty()
    : migratedCount = 0,
      deduplicatedCount = 0,
      uncertainRules = const <UncertainLegacyProcessRule>[];

  final int migratedCount;
  final int deduplicatedCount;
  final List<UncertainLegacyProcessRule> uncertainRules;

  bool get hasUncertainRules => uncertainRules.isNotEmpty;

  bool get hasChanges => migratedCount > 0 || deduplicatedCount > 0;
}

class AppProxyMigrationPlan {
  const AppProxyMigrationPlan({
    required this.rulesToPutGlobal,
    required this.privateRuleIdsToDeleteByProfile,
    required this.report,
  });

  final List<Rule> rulesToPutGlobal;
  final Map<int, List<int>> privateRuleIdsToDeleteByProfile;
  final AppProxyMigrationReport report;
}

AppProxyMigrationClassification classifyLegacyCustomRule(Rule rule) {
  if (rule.ruleAction != RuleAction.PROCESS_PATH) {
    return AppProxyMigrationClassification.otherRule;
  }
  final content = rule.content?.trim() ?? '';
  final target = rule.ruleTarget?.trim() ?? '';
  final hasPathSeparator = content.contains(r'\') || content.contains('/');
  final isExe = content.toLowerCase().endsWith('.exe');
  final hasStandardFlags =
      !rule.noResolve &&
      !rule.src &&
      (rule.subRule == null || rule.subRule!.isEmpty) &&
      (rule.ruleProvider == null || rule.ruleProvider!.isEmpty);

  if (content.isNotEmpty &&
      !content.contains(',') &&
      hasPathSeparator &&
      isExe &&
      hasStandardFlags &&
      target.isNotEmpty) {
    return AppProxyMigrationClassification.appProxyExe;
  }
  return AppProxyMigrationClassification.uncertainProcessPath;
}

AppProxyMigrationPlan planAppProxyCustomMigration({
  required List<Rule> globalRules,
  required Map<int, ({String label, List<Rule> rules})> customProfileRules,
  int Function()? generateId,
}) {
  final nextId = generateId ?? () => snowflake.id;
  final knownGlobalPaths = <String>{
    for (final rule in globalRules)
      if (rule.ruleAction == RuleAction.PROCESS_PATH &&
          (rule.content?.trim().isNotEmpty ?? false))
        normalizeWindowsExecutablePath(rule.content!),
  };

  final rulesToPutGlobal = <Rule>[];
  final privateRuleIdsToDeleteByProfile = <int, List<int>>{};
  final uncertainRules = <UncertainLegacyProcessRule>[];
  var migratedCount = 0;
  var deduplicatedCount = 0;

  for (final MapEntry(key: profileId, value: entry)
      in customProfileRules.entries) {
    for (final rule in entry.rules) {
      switch (classifyLegacyCustomRule(rule)) {
        case AppProxyMigrationClassification.otherRule:
          continue;
        case AppProxyMigrationClassification.uncertainProcessPath:
          uncertainRules.add(
            UncertainLegacyProcessRule(
              profileId: profileId,
              profileLabel: entry.label,
              rule: rule,
            ),
          );
        case AppProxyMigrationClassification.appProxyExe:
          final key = normalizeWindowsExecutablePath(rule.content!);
          privateRuleIdsToDeleteByProfile
              .putIfAbsent(profileId, () => <int>[])
              .add(rule.id);
          if (knownGlobalPaths.add(key)) {
            rulesToPutGlobal.add(rule.copyWith(id: nextId(), order: null));
            migratedCount++;
          } else {
            deduplicatedCount++;
          }
      }
    }
  }

  return AppProxyMigrationPlan(
    rulesToPutGlobal: rulesToPutGlobal,
    privateRuleIdsToDeleteByProfile: privateRuleIdsToDeleteByProfile,
    report: AppProxyMigrationReport(
      migratedCount: migratedCount,
      deduplicatedCount: deduplicatedCount,
      uncertainRules: uncertainRules,
    ),
  );
}
