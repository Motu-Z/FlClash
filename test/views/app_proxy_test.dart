import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/database/database.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/views/app_proxy/app_proxy_models.dart';
import 'package:fl_clash/views/app_proxy/app_proxy_provider.dart';
import 'package:fl_clash/views/app_proxy/app_proxy_rules.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';
import 'package:rust_api/rust_api.dart' show RunningProcessInfo;

import '../helpers/app_paths.dart';
import '../helpers/preferences.dart';

class _TestGlobalRules extends GlobalRules {
  _TestGlobalRules(this.loader);

  final Future<List<Rule>> Function() loader;

  @override
  Stream<List<Rule>> build() => Stream.fromFuture(loader());

  @override
  void optimistic(List<Rule> next, FutureOr<void> Function() action) {
    value = next;
  }
}

class _TestProfileRules extends ProfileRules {
  _TestProfileRules(this.loader);

  final Future<List<Rule>> Function() loader;

  @override
  Stream<List<Rule>> build(int profileId) => Stream.fromFuture(loader());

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

  group('AppProxy rule generation and validation', () {
    const groups = ['Auto', 'HK-Node', 'US-Node'];

    test('builds PROCESS-PATH rules for PROXY, DIRECT, and BLOCK', () {
      final proxyRule = buildAppProxyRule(
        executablePath: r'C:\Apps\Browser\chrome.exe',
        mode: AppProxyMode.proxy,
        proxyGroup: 'HK-Node',
        availableGroups: groups,
      );
      expect(proxyRule.ruleAction, RuleAction.PROCESS_PATH);
      expect(proxyRule.content, r'C:\Apps\Browser\chrome.exe');
      expect(proxyRule.ruleTarget, 'HK-Node');
      expect(
        proxyRule.rawValue,
        r'PROCESS-PATH,C:\Apps\Browser\chrome.exe,HK-Node',
      );

      final directRule = buildAppProxyRule(
        executablePath: r'C:\Apps\Browser\chrome.exe',
        mode: AppProxyMode.direct,
        availableGroups: groups,
      );
      expect(
        directRule.rawValue,
        r'PROCESS-PATH,C:\Apps\Browser\chrome.exe,DIRECT',
      );

      final blockRule = buildAppProxyRule(
        executablePath: r'C:\Apps\Browser\chrome.exe',
        mode: AppProxyMode.block,
        availableGroups: groups,
      );
      expect(
        blockRule.rawValue,
        r'PROCESS-PATH,C:\Apps\Browser\chrome.exe,REJECT',
      );
    });

    test(
      'rejects missing or non-existent proxy group without hardcoding PROXY',
      () {
        expect(
          () => buildAppProxyRule(
            executablePath: r'C:\Apps\app.exe',
            mode: AppProxyMode.proxy,
            proxyGroup: 'PROXY',
            availableGroups: groups,
          ),
          throwsA(isA<MessageException>()),
        );
        expect(
          () => buildAppProxyRule(
            executablePath: r'C:\Apps\app.exe',
            mode: AppProxyMode.proxy,
            availableGroups: const [],
          ),
          throwsA(isA<MessageException>()),
        );
      },
    );

    test(
      'preserves spaces and Unicode characters and rejects commas in paths',
      () {
        const path = r'C:\Program Files (x86)\腾讯软件\微信客户端 2.0\WeChat.exe';
        final rule = buildAppProxyRule(
          executablePath: path,
          mode: AppProxyMode.proxy,
          proxyGroup: 'Auto',
          availableGroups: groups,
        );

        expect(rule.rawValue, 'PROCESS-PATH,$path,Auto');
        final reparsed = Rule.parse(rule.rawValue);
        expect(reparsed.ruleAction, RuleAction.PROCESS_PATH);
        expect(reparsed.content, path);
        expect(reparsed.ruleTarget, 'Auto');

        expect(
          () => buildAppProxyRule(
            executablePath: r'C:\Apps\Bad,Path\app.exe',
            mode: AppProxyMode.direct,
            availableGroups: groups,
          ),
          throwsA(isA<MessageException>()),
        );
      },
    );
  });

  group('AppProxy mode switching and deduplication', () {
    const groups = ['Select', 'HK'];

    test('updates existing rule in place and flags duplicates for removal', () {
      final initial = [
        const Rule(
          id: 101,
          ruleAction: RuleAction.PROCESS_PATH,
          content: r'C:\Program Files\App\app.exe',
          ruleTarget: 'Select',
          order: 'a0',
        ),
        const Rule(
          id: 102,
          ruleAction: RuleAction.PROCESS_PATH,
          content: r'c:/program files/app/app.exe',
          ruleTarget: 'DIRECT',
          order: 'a1',
        ),
      ];

      final upsertDirect = prepareAppRuleUpsert(
        currentRules: initial,
        executablePath: r'C:\Program Files\App\app.exe',
        mode: AppProxyMode.direct,
        availableGroups: groups,
      );
      expect(upsertDirect.updatedRule.id, 101);
      expect(upsertDirect.updatedRule.order, 'a0');
      expect(upsertDirect.updatedRule.ruleTarget, 'DIRECT');
      expect(upsertDirect.duplicateIds, [102]);

      final upsertBlock = prepareAppRuleUpsert(
        currentRules: [upsertDirect.updatedRule],
        executablePath: r'C:\Program Files\App\app.exe',
        mode: AppProxyMode.block,
        availableGroups: groups,
      );
      expect(upsertBlock.updatedRule.id, 101);
      expect(upsertBlock.updatedRule.ruleTarget, 'REJECT');
      expect(upsertBlock.duplicateIds, isEmpty);
    });
  });

  group('AppProxy process merging, manual apps, and missing path detection', () {
    test(
      'merges same-path processes and manual entries without merging different paths',
      () {
        final running = [
          const RunningProcessInfo(
            pid: 1001,
            name: 'app.exe',
            executablePath: r'C:\Apps\Alpha\app.exe',
          ),
          const RunningProcessInfo(
            pid: 1002,
            name: 'app.exe',
            executablePath: r'c:\apps\alpha\app.exe',
          ),
          const RunningProcessInfo(
            pid: 2001,
            name: 'app.exe',
            executablePath: r'D:\Tools\Beta\app.exe',
          ),
        ];
        final globalRules = [
          const Rule(
            id: 50,
            ruleAction: RuleAction.PROCESS_PATH,
            content: r'C:\Apps\Alpha\app.exe',
            ruleTarget: 'HK',
          ),
          const Rule(
            id: 51,
            ruleAction: RuleAction.PROCESS_PATH,
            content: r'C:\Offline\ClosedApp.exe',
            ruleTarget: 'REJECT',
          ),
        ];

        final merged = mergeRunningAndConfiguredApps(
          runningProcesses: running,
          globalRules: globalRules,
          manualPaths: const [
            r'c:\apps\alpha\app.exe',
            r'D:\Apps\Example\example.exe',
            r'd:\apps\example\example.exe',
          ],
          missingPaths: const {r'd:\apps\example\example.exe'},
        );

        expect(merged.length, 4);

        final alpha = merged.firstWhere(
          (item) => item.normalizedPath == r'c:\apps\alpha\app.exe',
        );
        expect(alpha.pids, [1001, 1002]);
        expect(alpha.mode, AppProxyMode.proxy);
        expect(alpha.targetGroup, 'HK');
        expect(alpha.isRunning, isTrue);
        expect(alpha.isManual, isTrue);
        expect(alpha.pathExists, isTrue);

        final beta = merged.firstWhere(
          (item) => item.normalizedPath == r'd:\tools\beta\app.exe',
        );
        expect(beta.pids, [2001]);
        expect(beta.mode, isNull);
        expect(beta.isManual, isFalse);

        final manual = merged.firstWhere(
          (item) => item.normalizedPath == r'd:\apps\example\example.exe',
        );
        expect(manual.pids, isEmpty);
        expect(manual.mode, isNull);
        expect(manual.isManual, isTrue);
        expect(manual.pathExists, isFalse);

        final offline = merged.firstWhere(
          (item) => item.normalizedPath == r'c:\offline\closedapp.exe',
        );
        expect(offline.pids, isEmpty);
        expect(offline.isRunning, isFalse);
        expect(offline.mode, AppProxyMode.block);
        expect(offline.pathExists, isTrue);
      },
    );
  });

  group('AppProxy manual path persistence across restarts', () {
    const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('app_proxy_test_');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (_) async => tempDir.path);
      await useAppPaths(tempDir);
      await mockPreferences({});
      AppProxyNotifier.processFetcher = () async => const [];
      AppProxyNotifier.readManualPaths = preferences.getWindowsAppProxyPaths;
      AppProxyNotifier.writeManualPaths = preferences.saveWindowsAppProxyPaths;
      AppProxyNotifier.checkPathExists = (_) async => false;
    });

    tearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, null);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test(
      'persists manual EXE paths in default mode and deduplicates case-insensitively',
      () async {
        final container1 = ProviderContainer();
        addTearDown(container1.dispose);

        final notifier1 = container1.read(appProxyProvider.notifier);
        await notifier1.loadPersistedApps();

        final addedFirst = await notifier1.addManualPath(
          r'D:\Apps\Example\example.exe',
        );
        final addedDup = await notifier1.addManualPath(
          r'd:\apps\example\example.exe',
        );
        expect(addedFirst, isTrue);
        expect(addedDup, isFalse);

        final saved = await preferences.getWindowsAppProxyPaths();
        expect(saved, [r'D:\Apps\Example\example.exe']);

        final container2 = ProviderContainer();
        addTearDown(container2.dispose);
        await container2.read(appProxyProvider.notifier).loadPersistedApps();

        final restoredState = container2.read(appProxyProvider);
        expect(restoredState.manualPaths, [r'D:\Apps\Example\example.exe']);
        expect(
          restoredState.missingPaths,
          contains(r'd:\apps\example\example.exe'),
        );

        await container2
            .read(appProxyProvider.notifier)
            .removeManualPath(r'D:\Apps\Example\example.exe');
        expect(await preferences.getWindowsAppProxyPaths(), isEmpty);
      },
    );

    test(
      'serializes initial load with immediate addManualPath and allows comma paths in manual list',
      () async {
        final readStarted = Completer<void>();
        final readCompleter = Completer<List<String>>();
        var persisted = <String>[];
        AppProxyNotifier.readManualPaths = () {
          if (!readStarted.isCompleted) {
            readStarted.complete();
          }
          return readCompleter.future;
        };
        AppProxyNotifier.writeManualPaths = (paths) async {
          persisted = List<String>.from(paths);
        };

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final notifier = container.read(appProxyProvider.notifier);
        await readStarted.future;

        final addNewFuture = notifier.addManualPath(r'D:\Apps\New\new.exe');
        final addCommaFuture = notifier.addManualPath(
          r'D:\Apps\Comma,App\app.exe',
        );

        readCompleter.complete([r'C:\Apps\Old\old.exe']);

        expect(await addNewFuture, isTrue);
        expect(await addCommaFuture, isTrue);
        expect(persisted, [
          r'C:\Apps\Old\old.exe',
          r'D:\Apps\New\new.exe',
          r'D:\Apps\Comma,App\app.exe',
        ]);
        expect(container.read(appProxyProvider).manualPaths, persisted);
      },
    );
  });

  group('AppProxy Drift persistence, subscription update, and priority', () {
    late Database db;

    setUp(() async {
      db = Database(NativeDatabase.memory());
      await db.profilesDao.putAll([
        const Profile(id: 1, autoUpdateDuration: Duration.zero).toCompanion(),
      ]);
    });

    tearDown(() async {
      await db.close();
    });

    test(
      'persists global PROCESS-PATH rules across reload and subscription updates',
      () async {
        final appRule = buildAppProxyRule(
          existingId: 9001,
          existingOrder: 'a',
          executablePath: r'C:\Program Files\My App\测试.exe',
          mode: AppProxyMode.proxy,
          proxyGroup: 'NodeGroup',
          availableGroups: const ['NodeGroup'],
        );
        await db.rulesDao.putRule(appRule);

        await db.batch((b) {
          db.rulesDao.setProfileRulesWithBatch(1, b, const [
            Rule(
              id: 2001,
              ruleAction: RuleAction.DOMAIN_SUFFIX,
              content: 'example.com',
              ruleTarget: 'DIRECT',
            ),
          ]);
        });

        final reloadedGlobal = await db.rulesDao.queryGlobalRules().get();
        expect(reloadedGlobal.length, 1);
        expect(reloadedGlobal.first.ruleAction, RuleAction.PROCESS_PATH);
        expect(reloadedGlobal.first.content, r'C:\Program Files\My App\测试.exe');
        expect(reloadedGlobal.first.ruleTarget, 'NodeGroup');

        await db.batch((b) {
          db.rulesDao.setProfileRulesWithBatch(1, b, const [
            Rule(id: 2002, ruleAction: RuleAction.MATCH, ruleTarget: 'DIRECT'),
          ]);
        });

        final afterSubUpdate = await db.rulesDao.queryGlobalRules().get();
        expect(afterSubUpdate.map((r) => r.id), [9001]);
      },
    );

    test(
      'places global PROCESS-PATH rules ahead of subscription rules in makeRealProfileTask',
      () async {
        final appRule = buildAppProxyRule(
          existingId: 9002,
          executablePath: r'C:\Program Files\Game\game.exe',
          mode: AppProxyMode.direct,
          availableGroups: const ['Auto'],
        );
        final result = await makeRealProfileTask(
          MakeRealProfileState(
            profilesPath: '/profiles',
            profileId: 1,
            profileType: ProfileType.url,
            rawConfig: <String, dynamic>{
              'rules': <String>['DOMAIN-SUFFIX,google.com,Auto', 'MATCH,Auto'],
            },
            realPatchConfig: const PatchClashConfig(),
            appendSystemDns: false,
            proxyGroups: const [],
            rules: const [],
            addedRules: [appRule],
            defaultUA: 'FlClash-Test',
          ),
        );
        final config = loadYaml(result.yaml) as YamlMap;
        final rules = (config['rules'] as YamlList).cast<String>().toList();

        expect(rules, [
          r'PROCESS-PATH,C:\Program Files\Game\game.exe,DIRECT',
          'DOMAIN-SUFFIX,google.com,Auto',
          'MATCH,Auto',
        ]);
      },
    );
  });

  group('Default routing preservation and regression scenarios', () {
    const subscriptionRules = <String>[
      'DOMAIN-SUFFIX,bing.com,DIRECT',
      'DOMAIN-SUFFIX,gemini.google.com,NodeGroup',
      'GEOSITE,google,NodeGroup',
      'RULE-SET,cn_domains,DIRECT',
      'IP-CIDR,192.168.0.0/16,DIRECT,no-resolve',
      'MATCH,NodeGroup',
    ];

    Map<String, dynamic> buildSubscriptionRawConfig() => <String, dynamic>{
      'proxies': const [
        <String, dynamic>{
          'name': 'HK-01',
          'type': 'ss',
          'server': '1.1.1.1',
          'port': 443,
        },
      ],
      'proxy-groups': const [
        <String, dynamic>{
          'name': 'NodeGroup',
          'type': 'select',
          'proxies': ['HK-01'],
        },
      ],
      'rule-providers': const <String, dynamic>{
        'cn_domains': <String, dynamic>{
          'type': 'http',
          'behavior': 'domain',
          'url': 'https://example.com/cn.yaml',
          'interval': 86400,
        },
      },
      'rules': List<String>.from(subscriptionRules),
    };

    List<String> extractRules(RealProfile profile) =>
        ((loadYaml(profile.yaml) as YamlMap)['rules'] as YamlList)
            .cast<String>()
            .toList();

    test(
      'preserves exact subscription rules, rule-providers, and MATCH when no app rules are set',
      () async {
        final result = await makeRealProfileTask(
          MakeRealProfileState(
            profilesPath: '/profiles',
            profileId: 1,
            profileType: ProfileType.url,
            rawConfig: buildSubscriptionRawConfig(),
            realPatchConfig: const PatchClashConfig(),
            appendSystemDns: false,
            proxyGroups: const [],
            rules: const [],
            addedRules: const [],
            defaultUA: 'FlClash-Test',
          ),
        );
        final config = loadYaml(result.yaml) as YamlMap;
        final rules = (config['rules'] as YamlList).cast<String>().toList();

        expect(rules, subscriptionRules);
        expect(config['find-process-mode'], 'strict');
        expect(
          (config['rule-providers'] as YamlMap).containsKey('cn_domains'),
          isTrue,
        );
      },
    );

    test(
      'isolates single PROCESS-PATH rule (PROXY/DIRECT/BLOCK) and restores baseline on Default',
      () async {
        const gamePath = r'C:\Games\Demo\demo.exe';
        const groups = ['NodeGroup', 'BackupGroup'];

        final proxyRule = buildAppProxyRule(
          existingId: 9101,
          executablePath: gamePath,
          mode: AppProxyMode.proxy,
          proxyGroup: 'BackupGroup',
          availableGroups: groups,
        );
        final proxyConfig = await makeRealProfileTask(
          MakeRealProfileState(
            profilesPath: '/profiles',
            profileId: 1,
            profileType: ProfileType.url,
            rawConfig: buildSubscriptionRawConfig(),
            realPatchConfig: const PatchClashConfig(),
            appendSystemDns: false,
            proxyGroups: const [],
            rules: const [],
            addedRules: [proxyRule],
            defaultUA: 'FlClash-Test',
          ),
        );
        final proxyRules = extractRules(proxyConfig);
        expect(proxyRules, [
          'PROCESS-PATH,$gamePath,BackupGroup',
          ...subscriptionRules,
        ]);

        final switched = prepareAppRuleUpsert(
          currentRules: [proxyRule],
          executablePath: gamePath,
          mode: AppProxyMode.block,
          availableGroups: groups,
        );
        final blockConfig = await makeRealProfileTask(
          MakeRealProfileState(
            profilesPath: '/profiles',
            profileId: 1,
            profileType: ProfileType.url,
            rawConfig: buildSubscriptionRawConfig(),
            realPatchConfig: const PatchClashConfig(),
            appendSystemDns: false,
            proxyGroups: const [],
            rules: const [],
            addedRules: [switched.updatedRule],
            defaultUA: 'FlClash-Test',
          ),
        );
        final blockRules = extractRules(blockConfig);
        expect(blockRules, [
          'PROCESS-PATH,$gamePath,REJECT',
          ...subscriptionRules,
        ]);

        final clearedIds = findAppRuleIds(
          currentRules: [switched.updatedRule],
          executablePath: gamePath,
        );
        expect(clearedIds, [9101]);

        final defaultConfig = await makeRealProfileTask(
          MakeRealProfileState(
            profilesPath: '/profiles',
            profileId: 1,
            profileType: ProfileType.url,
            rawConfig: buildSubscriptionRawConfig(),
            realPatchConfig: const PatchClashConfig(),
            appendSystemDns: false,
            proxyGroups: const [],
            rules: const [],
            addedRules: const [],
            defaultUA: 'FlClash-Test',
          ),
        );
        final defaultRules = extractRules(defaultConfig);
        expect(defaultRules, subscriptionRules);
      },
    );

    test(
      'demonstrates browser PROCESS-PATH rule precedes domain rules (Bing/Gemini) in generated config',
      () async {
        const browserPath =
            r'C:\Program Files\Microsoft\Edge\Application\msedge.exe';
        final browserRule = buildAppProxyRule(
          existingId: 9102,
          executablePath: browserPath,
          mode: AppProxyMode.direct,
          availableGroups: const ['NodeGroup'],
        );
        final result = await makeRealProfileTask(
          MakeRealProfileState(
            profilesPath: '/profiles',
            profileId: 1,
            profileType: ProfileType.url,
            rawConfig: buildSubscriptionRawConfig(),
            realPatchConfig: const PatchClashConfig(),
            appendSystemDns: false,
            proxyGroups: const [],
            rules: const [],
            addedRules: [browserRule],
            defaultUA: 'FlClash-Test',
          ),
        );
        final rules = extractRules(result);

        expect(rules.indexOf('PROCESS-PATH,$browserPath,DIRECT'), 0);
        expect(rules.indexOf('DOMAIN-SUFFIX,bing.com,DIRECT'), 1);
        expect(rules.indexOf('DOMAIN-SUFFIX,gemini.google.com,NodeGroup'), 2);
      },
    );

    test(
      'merges global addedRules into custom profile ahead of MATCH and after custom domain rules',
      () async {
        const customRules = [
          Rule(
            id: 3001,
            ruleAction: RuleAction.DOMAIN_SUFFIX,
            content: 'bing.com',
            ruleTarget: 'DIRECT',
          ),
          Rule(
            id: 3002,
            ruleAction: RuleAction.DOMAIN_SUFFIX,
            content: 'gemini.google.com',
            ruleTarget: 'NodeGroup',
          ),
          Rule(id: 3003, ruleAction: RuleAction.MATCH, ruleTarget: 'NodeGroup'),
        ];
        final globalAppRule = buildAppProxyRule(
          existingId: 9103,
          executablePath: r'C:\Apps\Other\other.exe',
          mode: AppProxyMode.block,
          availableGroups: const ['NodeGroup'],
        );

        final result = await makeRealProfileTask(
          MakeRealProfileState(
            profilesPath: '/profiles',
            profileId: 2,
            profileType: ProfileType.custom,
            rawConfig: const <String, dynamic>{},
            realPatchConfig: const PatchClashConfig(),
            appendSystemDns: false,
            proxyGroups: const [],
            rules: customRules,
            addedRules: [globalAppRule],
            defaultUA: 'FlClash-Test',
          ),
        );
        final rules = extractRules(result);

        expect(rules, [
          'DOMAIN-SUFFIX,bing.com,DIRECT',
          'DOMAIN-SUFFIX,gemini.google.com,NodeGroup',
          r'PROCESS-PATH,C:\Apps\Other\other.exe,REJECT',
          'MATCH,NodeGroup',
        ]);
      },
    );

    test(
      'preserves profile addedRules ahead of global PROCESS-PATH and subscription rules',
      () async {
        const profileAddedRule = Rule(
          id: 9201,
          ruleAction: RuleAction.DOMAIN,
          content: 'priority.example.com',
          ruleTarget: 'DIRECT',
        );
        final globalProcessRule = buildAppProxyRule(
          existingId: 9202,
          executablePath: r'C:\Apps\Edge\msedge.exe',
          mode: AppProxyMode.proxy,
          proxyGroup: 'NodeGroup',
          availableGroups: const ['NodeGroup'],
        );
        final result = await makeRealProfileTask(
          MakeRealProfileState(
            profilesPath: '/profiles',
            profileId: 1,
            profileType: ProfileType.url,
            rawConfig: buildSubscriptionRawConfig(),
            realPatchConfig: const PatchClashConfig(),
            appendSystemDns: false,
            proxyGroups: const [],
            rules: const [],
            addedRules: [profileAddedRule, globalProcessRule],
            defaultUA: 'FlClash-Test',
          ),
        );
        final rules = extractRules(result);

        expect(rules, [
          'DOMAIN,priority.example.com,DIRECT',
          r'PROCESS-PATH,C:\Apps\Edge\msedge.exe,NodeGroup',
          ...subscriptionRules,
        ]);
      },
    );

    test(
      'confineProviders does not mutate unmodifiable nested maps and rewrites path in YAML',
      () async {
        final innerProvider = UnmodifiableMapView<String, dynamic>({
          'type': 'http',
          'behavior': 'domain',
          'url': 'https://example.com/cn.yaml',
          'interval': 86400,
        });
        final outerProviders = UnmodifiableMapView<String, dynamic>({
          'cn_domains': innerProvider,
        });
        final rawConfig = UnmodifiableMapView<String, dynamic>({
          'rule-providers': outerProviders,
          'rules': List<String>.unmodifiable(subscriptionRules),
        });

        final result = await makeRealProfileTask(
          MakeRealProfileState(
            profilesPath: '/profiles',
            profileId: 7,
            profileType: ProfileType.url,
            rawConfig: rawConfig,
            realPatchConfig: const PatchClashConfig(),
            appendSystemDns: false,
            proxyGroups: const [],
            rules: const [],
            addedRules: const [],
            defaultUA: 'FlClash-Test',
          ),
        );

        expect(innerProvider.containsKey('path'), isFalse);
        expect(outerProviders['cn_domains'], same(innerProvider));

        final config = loadYaml(result.yaml) as YamlMap;
        final ruleProviders = config['rule-providers'] as YamlMap;
        final cnDomains = ruleProviders['cn_domains'] as YamlMap;
        expect(
          cnDomains['path'].toString(),
          startsWith('/profiles/providers/7/rules/'),
        );
        expect(cnDomains['url'], 'https://example.com/cn.yaml');
        expect(cnDomains['behavior'], 'domain');
        expect(cnDomains['interval'], 86400);
        expect(
          (config['rules'] as YamlList).cast<String>().toList(),
          subscriptionRules,
        );
      },
    );
  });

  group('AppProxyNotifier scope routing and async rule race protection', () {
    const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('app_proxy_scope_test_');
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

    test(
      'routes custom profile app rules to globalRulesProvider, triggers reload, and enters YAML ahead of MATCH',
      () async {
        const customProfile = Profile(
          id: 42,
          type: ProfileType.custom,
          autoUpdateDuration: Duration.zero,
        );
        final setupRecorder = _RecordingSetupAction();
        final container = ProviderContainer(
          overrides: [
            currentProfileProvider.overrideWith((ref) => customProfile),
            groupsProvider.overrideWithBuild(
              (_, _) => const <Group>[
                Group(name: 'HK-Node', type: GroupType.Selector),
              ],
            ),
            globalRulesProvider.overrideWith(
              () => _TestGlobalRules(() async => const <Rule>[]),
            ),
            profileRulesProvider(42).overrideWith(
              () => _TestProfileRules(
                () async => const [
                  Rule(
                    id: 5001,
                    ruleAction: RuleAction.MATCH,
                    ruleTarget: 'DIRECT',
                    order: 'a1',
                  ),
                ],
              ),
            ),
            setupActionProvider.overrideWith(() => setupRecorder),
          ],
        );
        addTearDown(container.dispose);

        container.listen(setupActionProvider, (_, _) {});
        container.listen(profileRulesProvider(42), (_, _) {});
        container.listen(globalRulesProvider, (_, _) {});
        container.listen(appProxyActiveRulesProvider, (_, _) {});
        await container.read(profileRulesProvider(42).future);
        await container.read(globalRulesProvider.future);

        final notifier = container.read(appProxyProvider.notifier);
        await notifier.setAppMode(
          executablePath: r'C:\Apps\CustomApp\app.exe',
          mode: AppProxyMode.proxy,
          proxyGroup: 'HK-Node',
        );

        expect(setupRecorder.debounceCount, 1);
        final globalRules =
            container.read(globalRulesProvider).value ?? const <Rule>[];
        final customRules =
            container.read(profileRulesProvider(42)).value ?? const <Rule>[];
        expect(customRules.map((r) => r.id), [5001]);
        expect(globalRules.length, 1);
        expect(globalRules.first.ruleAction, RuleAction.PROCESS_PATH);
        expect(globalRules.first.ruleTarget, 'HK-Node');
        expect(container.read(appProxyActiveRulesProvider).value, globalRules);

        final built = await makeRealProfileTask(
          MakeRealProfileState(
            profilesPath: '/profiles',
            profileId: 42,
            profileType: ProfileType.custom,
            rawConfig: const <String, dynamic>{},
            realPatchConfig: const PatchClashConfig(),
            appendSystemDns: false,
            proxyGroups: const [],
            rules: customRules,
            addedRules: globalRules,
            defaultUA: 'FlClash-Test',
          ),
        );
        final yamlRules =
            ((loadYaml(built.yaml) as YamlMap)['rules'] as YamlList)
                .cast<String>()
                .toList();
        expect(yamlRules, [
          r'PROCESS-PATH,C:\Apps\CustomApp\app.exe,HK-Node',
          'MATCH,DIRECT',
        ]);

        await notifier.clearAppRule(r'C:\Apps\CustomApp\app.exe');
        expect(setupRecorder.debounceCount, 2);
        expect(container.read(globalRulesProvider).value, isEmpty);
        expect(
          container.read(profileRulesProvider(42)).value?.map((r) => r.id),
          [5001],
        );
      },
    );

    test(
      'waits for initial globalRulesProvider load, preserves id/order, and serializes concurrent rule updates',
      () async {
        const normalProfile = Profile(
          id: 10,
          type: ProfileType.url,
          autoUpdateDuration: Duration.zero,
        );
        final loadCompleter = Completer<List<Rule>>();
        final container = ProviderContainer(
          overrides: [
            currentProfileProvider.overrideWith((ref) => normalProfile),
            groupsProvider.overrideWithBuild(
              (_, _) => const [
                Group(name: 'NodeGroup', type: GroupType.Selector),
              ],
            ),
            globalRulesProvider.overrideWith(
              () => _TestGlobalRules(() => loadCompleter.future),
            ),
          ],
        );
        addTearDown(container.dispose);

        container.listen(globalRulesProvider, (_, _) {});
        final notifier = container.read(appProxyProvider.notifier);
        final setProxyFuture = notifier.setAppMode(
          executablePath: r'C:\Apps\Demo\demo.exe',
          mode: AppProxyMode.proxy,
          proxyGroup: 'NodeGroup',
        );
        final setDirectFuture = notifier.setAppMode(
          executablePath: r'C:\Apps\Demo\demo.exe',
          mode: AppProxyMode.direct,
        );

        loadCompleter.complete(const [
          Rule(
            id: 701,
            ruleAction: RuleAction.PROCESS_PATH,
            content: r'C:\Apps\Demo\demo.exe',
            ruleTarget: 'REJECT',
            order: 'a0',
          ),
          Rule(
            id: 702,
            ruleAction: RuleAction.PROCESS_PATH,
            content: r'c:/apps/demo/demo.exe',
            ruleTarget: 'DIRECT',
            order: 'a1',
          ),
        ]);

        await Future.wait([setProxyFuture, setDirectFuture]);
        final rulesAfterUpdate =
            container.read(globalRulesProvider).value ?? const <Rule>[];
        expect(rulesAfterUpdate.length, 1);
        expect(rulesAfterUpdate.first.id, 701);
        expect(rulesAfterUpdate.first.order, 'a0');
        expect(rulesAfterUpdate.first.ruleTarget, 'DIRECT');

        await notifier.clearAppRule(r'C:\Apps\Demo\demo.exe');
        expect(container.read(globalRulesProvider).value, isEmpty);
      },
    );
  });
}
