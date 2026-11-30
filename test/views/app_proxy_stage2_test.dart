import 'dart:async';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/features/connection/tracker_menu.dart';
import 'package:fl_clash/features/connection/tracker_rule_helper.dart';
import 'package:fl_clash/l10n/l10n.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/views/app_proxy/app_proxy_models.dart';
import 'package:fl_clash/views/app_proxy/app_proxy_provider.dart';
import 'package:fl_clash/views/app_proxy/app_proxy_rules.dart';
import 'package:fl_clash/views/app_proxy/app_proxy_view.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/material.dart' show MaterialApp;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';

import '../helpers/app_paths.dart';
import '../helpers/preferences.dart';

Future<List<Rule>> _emptyRules() async => const <Rule>[];

class _TestGlobalRules extends GlobalRules {
  _TestGlobalRules([this._loader = _emptyRules]);

  final Future<List<Rule>> Function() _loader;

  @override
  Stream<List<Rule>> build() => Stream.fromFuture(_loader());

  @override
  void optimistic(List<Rule> next, FutureOr<void> Function() action) {
    value = next;
  }
}

class _TestProfileRules extends ProfileRules {
  _TestProfileRules([this._loader = _emptyRules]);

  final Future<List<Rule>> Function() _loader;

  @override
  Stream<List<Rule>> build(int profileId) => Stream.fromFuture(_loader());

  @override
  void optimistic(List<Rule> next, FutureOr<void> Function() action) {
    value = next;
  }
}

class _RecordingSetupAction extends SetupAction {
  int debounceCount = 0;

  @override
  void build() {}

  @override
  void applyProfileDebounce({bool silence = false, bool force = false}) {
    debounceCount++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('app_proxy_stage2_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathChannel, (_) async => tempDir.path);
    await useAppPaths(tempDir);
    await mockPreferences({});
    AppProxyNotifier.processFetcher = () async => const [];
    AppProxyNotifier.readManualPaths = preferences.getWindowsAppProxyPaths;
    AppProxyNotifier.writeManualPaths = preferences.saveWindowsAppProxyPaths;
    AppProxyNotifier.checkPathExists = (_) async => true;
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathChannel, null);
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('Stage 2 unified global storage and profile switching', () {
    test('1-3: stores rules globally across profile switches', () async {
      const normalA = Profile(
        id: 1,
        label: 'ProfileA',
        type: ProfileType.url,
        autoUpdateDuration: Duration.zero,
      );
      const customB = Profile(
        id: 2,
        label: 'CustomB',
        type: ProfileType.custom,
        autoUpdateDuration: Duration.zero,
      );
      final setupRecorder = _RecordingSetupAction();
      final container = ProviderContainer(
        overrides: [
          profilesProvider.overrideWithValue(const [normalA, customB]),
          currentProfileIdProvider.overrideWithBuild((_, _) => 1),
          groupsProvider.overrideWithBuild(
            (_, _) => const [Group(name: 'GroupA', type: GroupType.Selector)],
          ),
          globalRulesProvider.overrideWith(_TestGlobalRules.new),
          profileRulesProvider(1).overrideWith(_TestProfileRules.new),
          profileRulesProvider(2).overrideWith(_TestProfileRules.new),
          setupActionProvider.overrideWith(() => setupRecorder),
        ],
      );
      addTearDown(container.dispose);

      container.listen(appProxyActiveRulesProvider, (_, _) {});
      container.listen(globalRulesProvider, (_, _) {});
      await container.read(globalRulesProvider.future);
      await container.read(profileRulesProvider(2).future);

      final notifier = container.read(appProxyProvider.notifier);
      await notifier.setAppMode(
        executablePath: r'C:\Apps\NormalApp\app.exe',
        mode: AppProxyMode.proxy,
        followActiveExit: true,
      );
      expect(container.read(globalRulesProvider).value?.length, 1);
      expect(container.read(profileRulesProvider(1)).value, isEmpty);

      container.read(currentProfileIdProvider.notifier).value = 2;
      await notifier.setAppMode(
        executablePath: r'C:\Apps\CustomApp\tool.exe',
        mode: AppProxyMode.direct,
      );
      final globalAfterCustom =
          container.read(globalRulesProvider).value ?? const <Rule>[];
      expect(globalAfterCustom.length, 2);
      expect(container.read(profileRulesProvider(2)).value, isEmpty);
      expect(container.read(appProxyActiveRulesProvider).value?.length, 2);

      container.read(currentProfileIdProvider.notifier).value = 1;
      expect(container.read(appProxyActiveRulesProvider).value?.length, 2);
    });
  });

  group('Stage 2 logical exit and invalid group handling', () {
    test('4-7: resolves logical exit and filters invalid groups', () async {
      final logicalRule = buildAppProxyRule(
        executablePath: r'C:\Apps\Browser\chrome.exe',
        mode: AppProxyMode.proxy,
        followActiveExit: true,
        availableGroups: const [],
      );
      final directRule = buildAppProxyRule(
        executablePath: r'C:\Apps\Local\local.exe',
        mode: AppProxyMode.direct,
        availableGroups: const [],
      );
      final rejectRule = buildAppProxyRule(
        executablePath: r'C:\Apps\Blocked\ad.exe',
        mode: AppProxyMode.block,
        availableGroups: const [],
      );
      final explicitGroupRule = buildAppProxyRule(
        executablePath: r'C:\Apps\Game\game.exe',
        mode: AppProxyMode.proxy,
        proxyGroup: 'GroupA',
        availableGroups: const ['GroupA'],
      );

      expect(logicalRule.customExit, isTrue);
      expect(logicalRule.ruleTarget, appProxyLogicalExitTarget);
      expect(directRule.customExit, isFalse);
      expect(directRule.ruleTarget, 'DIRECT');
      expect(rejectRule.customExit, isFalse);
      expect(rejectRule.ruleTarget, 'REJECT');

      final allRules = [logicalRule, explicitGroupRule, directRule, rejectRule];

      final builtA = await makeRealProfileTask(
        MakeRealProfileState(
          profilesPath: '/profiles',
          profileId: 1,
          profileType: ProfileType.url,
          rawConfig: const <String, dynamic>{
            'proxy-groups': [
              {
                'name': 'GroupA',
                'type': 'select',
                'proxies': ['DIRECT'],
              },
            ],
            'rules': ['MATCH,GroupA'],
          },
          realPatchConfig: const PatchClashConfig(),
          appendSystemDns: false,
          proxyGroups: const [],
          rules: const [],
          addedRules: allRules,
          defaultUA: 'FlClash-Test',
          defaultExitTarget: 'GroupA',
        ),
      );
      final yamlRulesA =
          ((loadYaml(builtA.yaml) as YamlMap)['rules'] as YamlList)
              .cast<String>()
              .toList();
      expect(yamlRulesA, [
        r'PROCESS-PATH,C:\Apps\Browser\chrome.exe,GroupA',
        r'PROCESS-PATH,C:\Apps\Game\game.exe,GroupA',
        r'PROCESS-PATH,C:\Apps\Local\local.exe,DIRECT',
        r'PROCESS-PATH,C:\Apps\Blocked\ad.exe,REJECT',
        'MATCH,GroupA',
      ]);

      final filteredOnB = findFilteredGlobalRules(
        addedRules: allRules,
        outbounds: const {'GroupB'},
      );
      expect(filteredOnB.map((r) => r.id), [explicitGroupRule.id]);

      final builtB = await makeRealProfileTask(
        MakeRealProfileState(
          profilesPath: '/profiles',
          profileId: 2,
          profileType: ProfileType.url,
          rawConfig: const <String, dynamic>{
            'proxy-groups': [
              {
                'name': 'GroupB',
                'type': 'select',
                'proxies': ['DIRECT'],
              },
            ],
            'rules': ['MATCH,GroupB'],
          },
          realPatchConfig: const PatchClashConfig(),
          appendSystemDns: false,
          proxyGroups: const [],
          rules: const [],
          addedRules: allRules,
          defaultUA: 'FlClash-Test',
          defaultExitTarget: 'GroupB',
        ),
      );
      final yamlRulesB =
          ((loadYaml(builtB.yaml) as YamlMap)['rules'] as YamlList)
              .cast<String>()
              .toList();
      expect(yamlRulesB, [
        r'PROCESS-PATH,C:\Apps\Browser\chrome.exe,GroupB',
        r'PROCESS-PATH,C:\Apps\Local\local.exe,DIRECT',
        r'PROCESS-PATH,C:\Apps\Blocked\ad.exe,REJECT',
        'MATCH,GroupB',
      ]);
      expect(yamlRulesB.any((line) => line.contains('game.exe')), isFalse);

      final entriesOnB = mergeRunningAndConfiguredApps(
        runningProcesses: const [],
        globalRules: allRules,
      );
      final logicalEntry = entriesOnB.firstWhere(
        (e) => e.normalizedPath == r'c:\apps\browser\chrome.exe',
      );
      final invalidEntry = entriesOnB.firstWhere(
        (e) => e.normalizedPath == r'c:\apps\game\game.exe',
      );
      expect(logicalEntry.isLogicalExit, isTrue);
      expect(hasValidProxyGroup(logicalEntry, const ['GroupB']), isTrue);
      expect(invalidEntry.isLogicalExit, isFalse);
      expect(invalidEntry.targetGroup, 'GroupA');
      expect(hasValidProxyGroup(invalidEntry, const ['GroupB']), isFalse);
    });
  });

  group('Stage 2 safe and idempotent historical migration', () {
    test('8-12: migrates custom .exe rules safely and idempotently', () async {
      const customProfile = Profile(
        id: 99,
        label: 'MyCustom',
        type: ProfileType.custom,
        autoUpdateDuration: Duration.zero,
      );
      const existingGlobalExe = Rule(
        id: 1001,
        ruleAction: RuleAction.PROCESS_PATH,
        content: r'C:\Apps\Shared\shared.exe',
        ruleTarget: 'DIRECT',
        order: 'a0',
      );
      const privateDuplicateExe = Rule(
        id: 2001,
        ruleAction: RuleAction.PROCESS_PATH,
        content: r'c:/apps/shared/shared.exe',
        ruleTarget: 'REJECT',
        order: 'a1',
      );
      const privateMigrateExe = Rule(
        id: 2002,
        ruleAction: RuleAction.PROCESS_PATH,
        content: r'C:\Apps\Legacy\legacy.exe',
        ruleTarget: 'HK-Node',
        order: 'a2',
      );
      const normalPrivateDomain = Rule(
        id: 2003,
        ruleAction: RuleAction.DOMAIN_SUFFIX,
        content: 'internal.corp',
        ruleTarget: 'DIRECT',
        order: 'a3',
      );
      const uncertainProcessRule = Rule(
        id: 2004,
        ruleAction: RuleAction.PROCESS_PATH,
        content: '/usr/bin/curl',
        ruleTarget: 'DIRECT',
        order: 'a4',
      );
      const uncertainFlagRule = Rule(
        id: 2005,
        ruleAction: RuleAction.PROCESS_PATH,
        content: r'C:\Apps\Special\flag.exe',
        ruleTarget: 'DIRECT',
        noResolve: true,
        order: 'a5',
      );

      final container = ProviderContainer(
        overrides: [
          profilesProvider.overrideWithValue(const [customProfile]),
          currentProfileIdProvider.overrideWithBuild((_, _) => 99),
          globalRulesProvider.overrideWith(
            () => _TestGlobalRules(() async => const [existingGlobalExe]),
          ),
          profileRulesProvider(99).overrideWith(
            () => _TestProfileRules(
              () async => const [
                privateDuplicateExe,
                privateMigrateExe,
                normalPrivateDomain,
                uncertainProcessRule,
                uncertainFlagRule,
              ],
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      container.listen(globalRulesProvider, (_, _) {});
      container.listen(profileRulesProvider(99), (_, _) {});
      await container.read(globalRulesProvider.future);
      await container.read(profileRulesProvider(99).future);

      final notifier = container.read(appProxyProvider.notifier);
      final firstReport = await notifier.migrateLegacyCustomRules();
      expect(firstReport.migratedCount, 1);
      expect(firstReport.deduplicatedCount, 1);
      expect(firstReport.uncertainRules.length, 2);

      final globalAfter =
          container.read(globalRulesProvider).value ?? const <Rule>[];
      expect(globalAfter.length, 2);
      final shared = globalAfter.firstWhere(
        (r) => r.content == r'C:\Apps\Shared\shared.exe',
      );
      expect(shared.ruleTarget, 'DIRECT');
      expect(
        globalAfter.any((r) => r.content == r'C:\Apps\Legacy\legacy.exe'),
        isTrue,
      );

      final privateAfter =
          container.read(profileRulesProvider(99)).value ?? const <Rule>[];
      expect(privateAfter.map((r) => r.id).toList(), [2003, 2004, 2005]);

      final secondReport = await notifier.migrateLegacyCustomRules();
      expect(secondReport.migratedCount, 0);
      expect(secondReport.deduplicatedCount, 0);
      expect(secondReport.uncertainRules.length, 2);
      expect(container.read(globalRulesProvider).value?.length, 2);
    });
  });

  group('Stage 2 UI & connection detail alignment', () {
    testWidgets('13: AppProxyView shows logical exit and warning banners', (
      tester,
    ) async {
      const customProfile = Profile(
        id: 7,
        label: 'Custom7',
        type: ProfileType.custom,
        autoUpdateDuration: Duration.zero,
        exitTargets: {'MATCH': 'HK-Main'},
      );
      const logicalRule = Rule(
        id: 3001,
        ruleAction: RuleAction.PROCESS_PATH,
        content: r'C:\Apps\Browser\chrome.exe',
        ruleTarget: 'MATCH',
        customExit: true,
      );
      const invalidRule = Rule(
        id: 3002,
        ruleAction: RuleAction.PROCESS_PATH,
        content: r'C:\Apps\Old\old.exe',
        ruleTarget: 'MissingGroup',
      );
      const uncertainRule = Rule(
        id: 3003,
        ruleAction: RuleAction.PROCESS_PATH,
        content: '/usr/bin/ssh',
        ruleTarget: 'DIRECT',
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            profilesProvider.overrideWithValue(const [customProfile]),
            currentProfileIdProvider.overrideWithBuild((_, _) => 7),
            groupsProvider.overrideWithBuild(
              (_, _) => const [
                Group(name: 'HK-Main', type: GroupType.Selector),
              ],
            ),
            globalRulesProvider.overrideWith(
              () => _TestGlobalRules(
                () async => const [logicalRule, invalidRule],
              ),
            ),
            profileRulesProvider(7).overrideWith(
              () => _TestProfileRules(() async => const [uncertainRule]),
            ),
          ],
          child: const MaterialApp(
            locale: Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: AppProxyView(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('跟随主出口 (HK-Main)'), findsOneWidget);
      expect(find.text('无效组: MissingGroup'), findsOneWidget);
      expect(find.textContaining('指向当前配置中不存在的代理组'), findsOneWidget);
      expect(find.textContaining('非标准 PROCESS-PATH 规则'), findsOneWidget);
    });

    testWidgets('14: trackerDetailMenuItems matches global rule on custom', (
      tester,
    ) async {
      const customProfile = Profile(
        id: 8,
        label: 'Custom8',
        type: ProfileType.custom,
        autoUpdateDuration: Duration.zero,
      );
      const globalProcRule = Rule(
        id: 4001,
        ruleAction: RuleAction.PROCESS_PATH,
        content: r'C:\Apps\Browser\chrome.exe',
        ruleTarget: 'MATCH',
        customExit: true,
      );
      final trackerInfo = TrackerInfo(
        id: 't1',
        metadata: const Metadata(
          network: 'tcp',
          host: 'example.com',
          destinationIP: '1.1.1.1',
          destinationPort: '443',
          processPath: r'C:\Apps\Browser\chrome.exe',
        ),
        rule: 'ProcessPath',
        rulePayload: r'C:\Apps\Browser\chrome.exe',
        chains: const ['HK-Main'],
        start: DateTime(2026, 1, 1),
        upload: 0,
        download: 0,
      );

      late List<PopupMenuItem> items;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            profilesProvider.overrideWithValue(const [customProfile]),
            currentProfileIdProvider.overrideWithBuild((_, _) => 8),
            globalRulesProvider.overrideWith(
              () => _TestGlobalRules(() async => const [globalProcRule]),
            ),
            profileRulesProvider(8).overrideWith(_TestProfileRules.new),
          ],
          child: MaterialApp(
            locale: const Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Consumer(
              builder: (context, ref, _) {
                watchConnectionRuleSources(ref);
                items = trackerDetailMenuItems(context, ref, trackerInfo);
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(items.any((item) => item.label == '编辑命中规则'), isTrue);
    });

    test('15: connection PROCESS-PATH defaults to global logical exit', () {
      const customProfile = Profile(
        id: 9,
        type: ProfileType.custom,
        autoUpdateDuration: Duration.zero,
      );
      final scopes = availableRuleScopes(customProfile);
      expect(scopes, const [
        ConnectionRuleScope.profile,
        ConnectionRuleScope.global,
      ]);

      final candidates = buildConnectionRuleCandidates(
        const Metadata(
          host: 'api.example.com',
          destinationIP: '8.8.8.8',
          processPath: r'C:\Apps\Client\client.exe',
        ),
      );
      final processCandidate = candidates.firstWhere(
        (c) => c.action == RuleAction.PROCESS_PATH,
      );
      expect(
        defaultRuleScopeForCandidate(
          candidate: processCandidate,
          scopes: scopes,
        ),
        ConnectionRuleScope.global,
      );
      final prefilled = processCandidate.toPrefilledRule();
      expect(prefilled.ruleAction, RuleAction.PROCESS_PATH);
      expect(prefilled.ruleTarget, appProxyLogicalExitTarget);
      expect(prefilled.customExit, isTrue);
    });
  });
}
