import 'package:drift/native.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/database/database.dart' as db;
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/database.dart';
import 'package:fl_clash/providers/state.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';

import '../helpers/test_profiles.dart';

class _TrackingSetupAction extends SetupAction {
  int debounceCalls = 0;

  @override
  void applyProfileDebounce({bool silence = false, bool force = false}) {
    debounceCalls++;
  }
}

List<String> _yamlRules(RealProfile built) =>
    ((loadYaml(built.yaml) as YamlMap)['rules'] as YamlList)
        .cast<String>()
        .toList();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Stage 1 global rules merge and target safety', () {
    late db.Database testDb;

    setUp(() async {
      testDb = db.Database(NativeDatabase.memory());
      db.database = testDb;
      await testDb.profilesDao.putAll([
        const Profile(
          id: 1,
          type: ProfileType.url,
          autoUpdateDuration: Duration.zero,
        ).toCompanion(),
        const Profile(
          id: 2,
          type: ProfileType.custom,
          autoUpdateDuration: Duration.zero,
        ).toCompanion(),
      ]);
    });

    tearDown(() async {
      await testDb.close();
    });

    test('normal and custom load global rules with DisabledRules', () async {
      const globalKeep = Rule(
        id: 101,
        ruleAction: RuleAction.PROCESS_PATH,
        content: r'C:\Apps\Browser\chrome.exe',
        ruleTarget: 'DIRECT',
        order: 'a0',
      );
      const globalDisabled = Rule(
        id: 102,
        ruleAction: RuleAction.DOMAIN_SUFFIX,
        content: 'blocked-global.example',
        ruleTarget: 'REJECT',
        order: 'a1',
      );
      const customOwn = Rule(
        id: 201,
        ruleAction: RuleAction.DOMAIN,
        content: 'bing.com',
        ruleTarget: 'DIRECT',
        order: 'a0',
      );
      const customMatch = Rule(
        id: 202,
        ruleAction: RuleAction.MATCH,
        ruleTarget: 'NodeGroup',
        order: 'a1',
      );

      await testDb.rulesDao.putRule(globalKeep);
      await testDb.rulesDao.putRule(globalDisabled);
      await testDb.rulesDao.putRule(customOwn, profileId: 2);
      await testDb.rulesDao.putRule(customMatch, profileId: 2);
      await testDb.rulesDao.putDisabled(2, 102);

      final normalAdded = await testDb.rulesDao.queryAddedRules(1).get();
      expect(normalAdded.map((r) => r.id), [101, 102]);

      final customGlobal = await testDb.rulesDao
          .queryEnabledGlobalRules(2)
          .get();
      expect(customGlobal.map((r) => r.id), [101]);

      final builtNormal = await makeRealProfileTask(
        MakeRealProfileState(
          profilesPath: '/profiles',
          profileId: 1,
          profileType: ProfileType.url,
          rawConfig: const <String, dynamic>{
            'rules': ['DOMAIN-SUFFIX,google.com,NodeGroup', 'MATCH,NodeGroup'],
          },
          realPatchConfig: const PatchClashConfig(),
          appendSystemDns: false,
          proxyGroups: const [],
          rules: const [],
          addedRules: normalAdded,
          outboundNames: const {'NodeGroup'},
          defaultUA: 'FlClash-Test',
        ),
      );
      expect(_yamlRules(builtNormal), [
        r'PROCESS-PATH,C:\Apps\Browser\chrome.exe,DIRECT',
        'DOMAIN-SUFFIX,blocked-global.example,REJECT',
        'DOMAIN-SUFFIX,google.com,NodeGroup',
        'MATCH,NodeGroup',
      ]);

      final customRules = await testDb.rulesDao.queryProfileRules(2).get();
      final builtCustom = await makeRealProfileTask(
        MakeRealProfileState(
          profilesPath: '/profiles',
          profileId: 2,
          profileType: ProfileType.custom,
          rawConfig: const <String, dynamic>{},
          realPatchConfig: const PatchClashConfig(),
          appendSystemDns: false,
          proxyGroups: const [
            ProxyGroup(
              id: 1,
              name: 'NodeGroup',
              type: GroupType.Selector,
              proxies: ['DIRECT'],
            ),
          ],
          rules: customRules,
          addedRules: customGlobal,
          outboundNames: const {'NodeGroup'},
          defaultUA: 'FlClash-Test',
        ),
      );
      expect(_yamlRules(builtCustom), [
        'DOMAIN,bing.com,DIRECT',
        r'PROCESS-PATH,C:\Apps\Browser\chrome.exe,DIRECT',
        'MATCH,NodeGroup',
      ]);
    });

    test('empty-rules custom profile merges global rules', () async {
      const globalRule = Rule(
        id: 301,
        ruleAction: RuleAction.PROCESS_PATH,
        content: r'C:\Apps\App\app.exe',
        ruleTarget: 'REJECT',
      );
      final built = await makeRealProfileTask(
        const MakeRealProfileState(
          profilesPath: '/profiles',
          profileId: 2,
          profileType: ProfileType.custom,
          rawConfig: <String, dynamic>{
            'rules': ['DOMAIN,should-not-use-raw.example,DIRECT'],
          },
          realPatchConfig: PatchClashConfig(),
          appendSystemDns: false,
          proxyGroups: [
            ProxyGroup(
              id: 1,
              name: 'NodeGroup',
              type: GroupType.Selector,
              proxies: ['DIRECT'],
            ),
          ],
          rules: [],
          addedRules: [globalRule],
          outboundNames: {'NodeGroup'},
          defaultUA: 'FlClash-Test',
        ),
      );

      expect(_yamlRules(built), [r'PROCESS-PATH,C:\Apps\App\app.exe,REJECT']);
      final yamlMap = loadYaml(built.yaml) as YamlMap;
      expect((yamlMap['proxy-groups'] as YamlList).length, 1);
    });

    test('Profile A to B preserves global rules and customExit', () async {
      const globalExitRule = Rule(
        id: 401,
        ruleAction: RuleAction.PROCESS_PATH,
        content: r'C:\Apps\Edge\msedge.exe',
        ruleTarget: 'AppExit',
        customExit: true,
      );

      final builtA = await makeRealProfileTask(
        const MakeRealProfileState(
          profilesPath: '/profiles',
          profileId: 10,
          profileType: ProfileType.url,
          rawConfig: <String, dynamic>{
            'rules': ['MATCH,GroupA'],
          },
          realPatchConfig: PatchClashConfig(),
          appendSystemDns: false,
          proxyGroups: [],
          rules: [],
          addedRules: [globalExitRule],
          exitTargets: {'AppExit': 'GroupA'},
          outboundNames: {'GroupA'},
          defaultUA: 'FlClash-Test',
        ),
      );
      expect(_yamlRules(builtA), [
        r'PROCESS-PATH,C:\Apps\Edge\msedge.exe,GroupA',
        'MATCH,GroupA',
      ]);

      final builtB = await makeRealProfileTask(
        const MakeRealProfileState(
          profilesPath: '/profiles',
          profileId: 11,
          profileType: ProfileType.url,
          rawConfig: <String, dynamic>{
            'rules': ['MATCH,GroupB'],
          },
          realPatchConfig: PatchClashConfig(),
          appendSystemDns: false,
          proxyGroups: [],
          rules: [],
          addedRules: [globalExitRule],
          outboundNames: {'GroupB'},
          defaultExitTarget: 'GroupB',
          defaultUA: 'FlClash-Test',
        ),
      );
      expect(_yamlRules(builtB), [
        r'PROCESS-PATH,C:\Apps\Edge\msedge.exe,GroupB',
        'MATCH,GroupB',
      ]);
    });

    test('omits nonexistent proxy groups and retains DB rule', () async {
      const invalidRule = Rule(
        id: 501,
        ruleAction: RuleAction.PROCESS_PATH,
        content: r'C:\Apps\MissingGroup\app.exe',
        ruleTarget: 'OldGroup',
      );
      const rules = [
        invalidRule,
        Rule(
          id: 502,
          ruleAction: RuleAction.DOMAIN,
          content: 'direct.example',
          ruleTarget: 'DIRECT',
        ),
        Rule(
          id: 503,
          ruleAction: RuleAction.DOMAIN,
          content: 'reject.example',
          ruleTarget: 'REJECT',
        ),
        Rule(
          id: 504,
          ruleAction: RuleAction.DOMAIN,
          content: 'valid.example',
          ruleTarget: 'ActiveGroup',
        ),
      ];

      for (final rule in rules) {
        await testDb.rulesDao.putRule(rule);
      }

      const outbounds = {'ActiveGroup'};
      final filtered = findFilteredGlobalRules(
        addedRules: rules,
        outbounds: outbounds,
      );
      expect(filtered.map((r) => r.id), [501]);
      expect(filtered.single.ruleTarget, 'OldGroup');

      final built = await makeRealProfileTask(
        const MakeRealProfileState(
          profilesPath: '/profiles',
          profileId: 12,
          profileType: ProfileType.url,
          rawConfig: <String, dynamic>{
            'rules': ['MATCH,ActiveGroup'],
          },
          realPatchConfig: PatchClashConfig(),
          appendSystemDns: false,
          proxyGroups: [],
          rules: [],
          addedRules: rules,
          outboundNames: outbounds,
          defaultUA: 'FlClash-Test',
        ),
      );

      expect(_yamlRules(built), [
        'DOMAIN,direct.example,DIRECT',
        'DOMAIN,reject.example,REJECT',
        'DOMAIN,valid.example,ActiveGroup',
        'MATCH,ActiveGroup',
      ]);

      final persisted = await testDb.rulesDao.queryGlobalRules().get();
      expect(persisted.firstWhere((r) => r.id == 501).ruleTarget, 'OldGroup');
    });

    test('deduplicates rules and keeps DOMAIN before PROCESS-PATH', () async {
      const localException = Rule(
        id: 601,
        ruleAction: RuleAction.DOMAIN,
        content: 'bing.com',
        ruleTarget: 'DIRECT',
      );
      const globalProcess = Rule(
        id: 602,
        ruleAction: RuleAction.PROCESS_PATH,
        content: r'C:\Apps\Edge\msedge.exe',
        ruleTarget: 'NodeGroup',
      );
      const customMatch = Rule(
        id: 603,
        ruleAction: RuleAction.MATCH,
        ruleTarget: 'NodeGroup',
      );

      final builtCustom = await makeRealProfileTask(
        const MakeRealProfileState(
          profilesPath: '/profiles',
          profileId: 2,
          profileType: ProfileType.custom,
          rawConfig: <String, dynamic>{},
          realPatchConfig: PatchClashConfig(),
          appendSystemDns: false,
          proxyGroups: [
            ProxyGroup(
              id: 1,
              name: 'NodeGroup',
              type: GroupType.Selector,
              proxies: ['DIRECT'],
            ),
          ],
          rules: [localException, customMatch],
          addedRules: [localException, globalProcess, globalProcess],
          outboundNames: {'NodeGroup'},
          defaultUA: 'FlClash-Test',
        ),
      );

      expect(_yamlRules(builtCustom), [
        'DOMAIN,bing.com,DIRECT',
        r'PROCESS-PATH,C:\Apps\Edge\msedge.exe,NodeGroup',
        'MATCH,NodeGroup',
      ]);

      final builtNormal = await makeRealProfileTask(
        const MakeRealProfileState(
          profilesPath: '/profiles',
          profileId: 1,
          profileType: ProfileType.url,
          rawConfig: <String, dynamic>{
            'rules': ['MATCH,NodeGroup'],
          },
          realPatchConfig: PatchClashConfig(),
          appendSystemDns: false,
          proxyGroups: [],
          rules: [],
          addedRules: [localException, globalProcess, globalProcess],
          outboundNames: {'NodeGroup'},
          defaultUA: 'FlClash-Test',
        ),
      );

      expect(_yamlRules(builtNormal), [
        'DOMAIN,bing.com,DIRECT',
        r'PROCESS-PATH,C:\Apps\Edge\msedge.exe,NodeGroup',
        'MATCH,NodeGroup',
      ]);
    });

    test('custom setupState and YAML refresh on global rule change', () async {
      const customProfile = Profile(
        id: 2,
        type: ProfileType.custom,
        autoUpdateDuration: Duration.zero,
      );
      const customMatch = Rule(
        id: 701,
        ruleAction: RuleAction.MATCH,
        ruleTarget: 'DIRECT',
        order: 'a0',
      );
      await testDb.rulesDao.putRule(customMatch, profileId: 2);

      final tracker = _TrackingSetupAction();
      final container = ProviderContainer(
        overrides: [
          profilesProvider.overrideWith(() => TestProfiles([customProfile])),
          currentProfileIdProvider.overrideWithBuild((_, _) => 2),
          setupActionProvider.overrideWith(() => tracker),
        ],
      );
      addTearDown(container.dispose);

      container.read(setupActionProvider.notifier).applyIfGlobalRulesUsed();
      expect(tracker.debounceCalls, 1);

      final stateBefore = await container.read(setupStateProvider(2).future);
      expect(stateBefore.addedRules, isEmpty);

      const addedGlobal = Rule(
        id: 702,
        ruleAction: RuleAction.PROCESS_PATH,
        content: r'C:\Apps\Demo\demo.exe',
        ruleTarget: 'DIRECT',
        order: 'a0',
      );
      await testDb.rulesDao.putRule(addedGlobal);
      container.invalidate(setupStateProvider(2));

      final stateAfterAdd = await container.read(setupStateProvider(2).future);
      expect(stateAfterAdd.addedRules.map((r) => r.id), [702]);
      final yamlAfterAdd = await makeRealProfileTask(
        MakeRealProfileState(
          profilesPath: '/profiles',
          profileId: 2,
          profileType: stateAfterAdd.profileType,
          rawConfig: const <String, dynamic>{},
          realPatchConfig: const PatchClashConfig(),
          appendSystemDns: false,
          proxyGroups: stateAfterAdd.proxyGroups,
          rules: stateAfterAdd.rules,
          addedRules: stateAfterAdd.addedRules,
          outboundNames: const <String>{},
          defaultUA: 'FlClash-Test',
        ),
      );
      expect(_yamlRules(yamlAfterAdd), [
        r'PROCESS-PATH,C:\Apps\Demo\demo.exe,DIRECT',
        'MATCH,DIRECT',
      ]);

      await testDb.rulesDao.putDisabled(2, 702);
      container.invalidate(setupStateProvider(2));

      final stateAfterDisable = await container.read(
        setupStateProvider(2).future,
      );
      expect(stateAfterDisable.addedRules, isEmpty);
      final yamlAfterDisable = await makeRealProfileTask(
        MakeRealProfileState(
          profilesPath: '/profiles',
          profileId: 2,
          profileType: stateAfterDisable.profileType,
          rawConfig: const <String, dynamic>{},
          realPatchConfig: const PatchClashConfig(),
          appendSystemDns: false,
          proxyGroups: stateAfterDisable.proxyGroups,
          rules: stateAfterDisable.rules,
          addedRules: stateAfterDisable.addedRules,
          outboundNames: const <String>{},
          defaultUA: 'FlClash-Test',
        ),
      );
      expect(_yamlRules(yamlAfterDisable), ['MATCH,DIRECT']);
    });
  });
}
