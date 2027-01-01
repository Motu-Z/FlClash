import 'package:fl_clash/common/common.dart';
import 'package:bridge/bridge.dart' show RunningProcessInfo;
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/views/app_proxy/app_proxy_models.dart';
import 'package:fl_clash/views/app_proxy/app_proxy_rules.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('AppProxy rule generation and validation', () {
    const groups = ['Auto', 'HK-Node', 'US-Node'];

    test('builds PROCESS-PATH rules for PROXY, DIRECT, and BLOCK', () {
      final proxyRule = buildAppProxyRule(
        existingId: 9001,
        executablePath: r'C:/Apps/chrome.exe',
        mode: AppProxyMode.proxy,
        proxyGroup: 'HK-Node',
        availableGroups: groups,
      );
      expect(proxyRule.id, 9001);
      expect(proxyRule.ruleAction, RuleAction.PROCESS_PATH);
      expect(proxyRule.content, r'C:/Apps/chrome.exe');
      expect(proxyRule.ruleTarget, 'HK-Node');
      expect(proxyRule.customExit, isFalse);

      final directRule = buildAppProxyRule(
        executablePath: r'C:/Apps/game.exe',
        mode: AppProxyMode.direct,
        availableGroups: groups,
      );
      expect(directRule.ruleTarget, RuleTarget.DIRECT.value);

      final blockRule = buildAppProxyRule(
        executablePath: r'C:/Apps/ads.exe',
        mode: AppProxyMode.block,
        availableGroups: groups,
      );
      expect(blockRule.ruleTarget, RuleTarget.REJECT.value);
    });

    test('logical exit resolves to MATCH with customExit', () {
      final selection = resolveAppRuleSelection(
        mode: AppProxyMode.proxy,
        followActiveExit: true,
        availableGroups: groups,
      );
      expect(selection.target, appProxyLogicalExitTarget);
      expect(selection.customExit, isTrue);

      final rule = buildAppProxyRule(
        executablePath: r'C:/Apps/edge.exe',
        mode: AppProxyMode.proxy,
        followActiveExit: true,
        availableGroups: groups,
      );
      expect(isLogicalExitAppProxyRule(rule), isTrue);
    });

    test('rejects empty paths, commas, and missing groups', () {
      expect(
        () => buildAppProxyRule(
          executablePath: '  ',
          mode: AppProxyMode.proxy,
          availableGroups: groups,
        ),
        throwsA(isA<MessageException>()),
      );
      expect(
        () => buildAppProxyRule(
          executablePath: r'C:/Apps/a,b.exe',
          mode: AppProxyMode.proxy,
          availableGroups: groups,
        ),
        throwsA(isA<MessageException>()),
      );
      expect(
        () => buildAppProxyRule(
          executablePath: r'C:/Apps/a.exe',
          mode: AppProxyMode.proxy,
          availableGroups: const [],
        ),
        throwsA(isA<MessageException>()),
      );
      expect(
        () => buildAppProxyRule(
          executablePath: r'C:/Apps/a.exe',
          mode: AppProxyMode.proxy,
          proxyGroup: 'Missing',
          availableGroups: groups,
        ),
        throwsA(isA<MessageException>()),
      );
    });
  });

  group('AppProxy upsert and duplicate cleanup', () {
    test('updates the first matching rule and flags the rest', () {
      const existing = [
        Rule(
          id: 1,
          ruleAction: RuleAction.PROCESS_PATH,
          content: r'C:/Apps/chrome.exe',
          ruleTarget: 'Auto',
        ),
        Rule(
          id: 2,
          ruleAction: RuleAction.PROCESS_PATH,
          content: r'c:/apps/CHROME.EXE',
          ruleTarget: 'US-Node',
        ),
        Rule(
          id: 3,
          ruleAction: RuleAction.DOMAIN,
          content: 'example.com',
          ruleTarget: 'DIRECT',
        ),
      ];
      final result = prepareAppRuleUpsert(
        currentRules: existing,
        executablePath: r'C:/Apps/Chrome.exe',
        mode: AppProxyMode.proxy,
        proxyGroup: 'HK-Node',
        availableGroups: const ['Auto', 'HK-Node', 'US-Node'],
      );
      expect(result.updatedRule.id, 1);
      expect(result.updatedRule.ruleTarget, 'HK-Node');
      expect(result.duplicateIds, [2]);
      expect(
        findAppRuleIds(
          currentRules: existing,
          executablePath: r'c:/apps/chrome.exe',
        ),
        [1, 2],
      );
    });

    test('validates proxy groups for entries', () {
      const proxyEntry = AppProxyEntry(
        executablePath: r'C:/a.exe',
        normalizedPath: r'c:/a.exe',
        appName: 'a',
        processName: 'a.exe',
        pids: [],
        mode: AppProxyMode.proxy,
        targetGroup: 'Gone',
      );
      expect(hasValidProxyGroup(proxyEntry, const ['Auto']), isFalse);
      expect(hasValidProxyGroup(proxyEntry, const ['Gone']), isTrue);
      const logicalEntry = AppProxyEntry(
        executablePath: r'C:/b.exe',
        normalizedPath: r'c:/b.exe',
        appName: 'b',
        processName: 'b.exe',
        pids: [],
        mode: AppProxyMode.proxy,
        isLogicalExit: true,
      );
      expect(hasValidProxyGroup(logicalEntry, const []), isTrue);
    });
  });

  group('AppProxy process merging, manual apps, and missing path detection', () {
    test('merges processes by path and separates same-name executables', () {
      final entries = mergeRunningAndConfiguredApps(
        runningProcesses: const [
          RunningProcessInfo(
            pid: 10,
            name: 'chrome.exe',
            executablePath: r'C:/Apps/Chrome/chrome.exe',
          ),
          RunningProcessInfo(
            pid: 11,
            name: 'chrome.exe',
            executablePath: r'c:/apps/chrome/CHROME.EXE',
          ),
          RunningProcessInfo(
            pid: 12,
            name: 'chrome.exe',
            executablePath: r'D:/Other/chrome.exe',
          ),
          RunningProcessInfo(
            pid: 13,
            name: 'notepad.exe',
            executablePath: r'C:/Windows/notepad.exe',
          ),
        ],
        globalRules: const [
          Rule(
            id: 100,
            ruleAction: RuleAction.PROCESS_PATH,
            content: r'C:/Apps/Chrome/chrome.exe',
            ruleTarget: 'Auto',
          ),
        ],
        manualPaths: const [r'E:/Manual/old.exe'],
        missingPaths: {normalizeWindowsExecutablePath(r'E:/Manual/old.exe')},
      );

      final chromeC = entries.firstWhere(
        (e) => e.normalizedPath == normalizeWindowsExecutablePath(r'C:/Apps/Chrome/chrome.exe'),
      );
      expect(chromeC.pids, [10, 11]);
      expect(chromeC.mode, AppProxyMode.proxy);
      expect(chromeC.targetGroup, 'Auto');
      expect(chromeC.ruleId, 100);
      expect(chromeC.isManual, isFalse);
      expect(chromeC.pathExists, isTrue);

      final chromeD = entries.firstWhere(
        (e) => e.normalizedPath == normalizeWindowsExecutablePath(r'D:/Other/chrome.exe'),
      );
      expect(chromeD.pids, [12]);
      expect(chromeD.mode, isNull);

      final manual = entries.firstWhere((e) => e.isManual);
      expect(manual.executablePath, r'E:/Manual/old.exe');
      expect(manual.isRunning, isFalse);
      expect(manual.pathExists, isFalse);
    });

    test('normalizes, deduplicates, and derives display names', () {
      expect(
        normalizeWindowsExecutablePath('"C:/Program Files/App/APP.exe"'),
        r'c:\program files\app\app.exe',
      );
      expect(
        deduplicateWindowsPaths([
          r'C:/Apps/a.exe',
          ' c:/apps/A.EXE ',
          '',
          r'D:/Apps/a.exe',
        ]),
        [r'C:/Apps/a.exe', r'D:/Apps/a.exe'],
      );
      expect(deriveAppDisplayName(r'C:/Apps/chrome.exe'), 'chrome');
      expect(
        deriveAppDisplayName(r'C:/Apps/chrome.exe', processName: 'chrome.exe'),
        'chrome',
      );
      expect(
        appProxyModeFromTarget('REJECT-DROP'),
        AppProxyMode.block,
      );
      expect(appProxyModeFromTarget('MATCH', customExit: true), AppProxyMode.proxy);
      expect(appProxyModeFromTarget('', customExit: true), AppProxyMode.proxy);
      expect(appProxyModeFromTarget('Auto'), AppProxyMode.proxy);
      expect(appProxyModeFromTarget(null), isNull);
    });
  });
}
