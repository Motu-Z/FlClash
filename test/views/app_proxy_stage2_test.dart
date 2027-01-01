import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/views/app_proxy/app_proxy_migration.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('AppProxy legacy custom rule migration', () {
    test('classifies legacy custom rules', () {
      const appRule = Rule(
        id: 1,
        ruleAction: RuleAction.PROCESS_PATH,
        content: r'C:/Apps/chrome.exe',
        ruleTarget: 'Auto',
      );
      const uncertain = Rule(
        id: 2,
        ruleAction: RuleAction.PROCESS_PATH,
        content: 'chrome.exe',
        ruleTarget: 'Auto',
      );
      const other = Rule(
        id: 3,
        ruleAction: RuleAction.DOMAIN,
        content: 'example.com',
        ruleTarget: 'DIRECT',
      );
      expect(
        classifyLegacyCustomRule(appRule),
        AppProxyMigrationClassification.appProxyExe,
      );
      expect(
        classifyLegacyCustomRule(uncertain),
        AppProxyMigrationClassification.uncertainProcessPath,
      );
      expect(
        classifyLegacyCustomRule(other),
        AppProxyMigrationClassification.otherRule,
      );
    });

    test('moves private app rules to global and deduplicates', () {
      var nextId = 500;
      final plan = planAppProxyCustomMigration(
        globalRules: const [
          Rule(
            id: 10,
            ruleAction: RuleAction.PROCESS_PATH,
            content: r'C:/Apps/chrome.exe',
            ruleTarget: 'Auto',
          ),
        ],
        customProfileRules: {
          1: (
            label: 'Custom A',
            rules: const [
              Rule(
                id: 11,
                ruleAction: RuleAction.PROCESS_PATH,
                content: r'c:/apps/CHROME.EXE',
                ruleTarget: 'Auto',
              ),
              Rule(
                id: 12,
                ruleAction: RuleAction.PROCESS_PATH,
                content: r'D:/Apps/new.exe',
                ruleTarget: 'DIRECT',
              ),
              Rule(
                id: 13,
                ruleAction: RuleAction.PROCESS_PATH,
                content: 'only-name.exe',
                ruleTarget: 'Auto',
              ),
              Rule(
                id: 14,
                ruleAction: RuleAction.DOMAIN,
                content: 'example.com',
                ruleTarget: 'DIRECT',
              ),
            ],
          ),
        },
        generateId: () => nextId++,
      );

      expect(plan.rulesToPutGlobal.map((r) => r.content), [r'D:/Apps/new.exe']);
      expect(plan.rulesToPutGlobal.single.id, 500);
      expect(plan.privateRuleIdsToDeleteByProfile, {1: [11, 12]});
      expect(plan.report.migratedCount, 1);
      expect(plan.report.deduplicatedCount, 1);
      expect(plan.report.uncertainRules.single.rule.id, 13);
      expect(plan.report.hasChanges, isTrue);
    });
  });
}
