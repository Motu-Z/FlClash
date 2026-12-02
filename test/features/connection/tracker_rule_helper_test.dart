import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/l10n/l10n.dart';
import 'package:fl_clash/features/connection/tracker_local_rule.dart';
import 'package:fl_clash/features/connection/tracker_rule_helper.dart';
import 'package:fl_clash/features/connection/tracker_selection.dart';
import 'package:fl_clash/features/form/form.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/host_scaffold.dart';
import '../../helpers/test_app.dart';

final _en = lookupAppLocalizations(const Locale('en'));
final _zh = lookupAppLocalizations(const Locale('zh'));

class _FakeGlobalRules extends GlobalRules {
  _FakeGlobalRules(this.initial);

  final List<Rule> initial;
  final List<Rule> saved = <Rule>[];

  @override
  Stream<List<Rule>> build() => Stream.value(initial);

  @override
  void optimistic(List<Rule> next, FutureOr<void> Function() action) {
    value = next;
  }

  @override
  void put(Rule rule) {
    saved.add(rule);
    super.put(rule);
  }
}

class _FakeProfileRules extends ProfileRules {
  _FakeProfileRules(this.initial);

  final List<Rule> initial;
  final List<Rule> saved = <Rule>[];

  @override
  Stream<List<Rule>> build(int profileId) => Stream.value(initial);

  @override
  void optimistic(List<Rule> next, FutureOr<void> Function() action) {
    value = next;
  }

  @override
  void put(Rule rule) {
    saved.add(rule);
    super.put(rule);
  }
}

class _FakeDisabledRuleIds extends ProfileDisabledRuleIds {
  _FakeDisabledRuleIds([this.initial = const <int>[]]);

  final List<int> initial;

  @override
  Stream<List<int>> build(int profileId) => Stream.value(initial);

  @override
  void put(int ruleId) {
    state = AsyncValue.data([...value, if (!value.contains(ruleId)) ruleId]);
  }

  @override
  void del(int ruleId) {
    state = AsyncValue.data(value.where((id) => id != ruleId).toList());
  }
}

class _FakeSetupAction extends SetupAction {
  int debounceCount = 0;

  @override
  void build() {}

  @override
  void applyProfileDebounce({bool silence = false, bool force = false}) {
    debounceCount++;
  }
}

TrackerInfo _buildTracker({
  String host = '',
  String destinationIP = '',
  String destinationPort = '443',
  String process = '',
  String processPath = '',
  String rule = '',
  String rulePayload = '',
  int? ruleIndex,
  DateTime? closedAt,
}) {
  return TrackerInfo(
    id: 'conn-1',
    start: DateTime(2026, 11, 30),
    closedAt: closedAt,
    metadata: Metadata(
      network: 'tcp',
      host: host,
      destinationIP: destinationIP,
      destinationPort: destinationPort,
      process: process,
      processPath: processPath,
    ),
    chains: const ['NodeGroup', 'HK-01'],
    rule: rule,
    rulePayload: rulePayload,
    ruleIndex: ruleIndex,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Connection rule candidates from Metadata', () {
    test(
      'prefers DOMAIN first and generates DOMAIN-SUFFIX, IP-CIDR, and PROCESS-PATH',
      () {
        final candidates = buildConnectionRuleCandidates(
          const Metadata(
            host: 'gemini.google.com',
            destinationIP: '142.250.190.46',
            processPath: r'C:\Program Files\Chrome\chrome.exe',
          ),
        );

        expect(candidates.map((c) => c.action).toList(), const [
          RuleAction.DOMAIN,
          RuleAction.DOMAIN_SUFFIX,
          RuleAction.IP_CIDR,
          RuleAction.PROCESS_PATH,
        ]);
        expect(candidates[0].content, 'gemini.google.com');
        expect(candidates[0].isProcessWide, isFalse);
        expect(candidates[1].content, 'google.com');
        expect(candidates[2].content, '142.250.190.46/32');
        expect(candidates[2].noResolve, isTrue);
        expect(candidates[3].content, r'C:\Program Files\Chrome\chrome.exe');
        expect(candidates[3].isProcessWide, isTrue);

        final prefilled = candidates[2].toPrefilledRule();
        expect(prefilled.ruleAction, RuleAction.IP_CIDR);
        expect(prefilled.content, '142.250.190.46/32');
        expect(prefilled.noResolve, isTrue);
      },
    );

    test('formats IPv6 destinationIP as /128 with noResolve', () {
      final candidates = buildConnectionRuleCandidates(
        const Metadata(destinationIP: '2001:4860:4860::8888'),
      );

      expect(candidates.length, 1);
      expect(candidates.first.action, RuleAction.IP_CIDR);
      expect(candidates.first.content, '2001:4860:4860::8888/128');
      expect(candidates.first.noResolve, isTrue);
    });

    test('returns empty list when metadata has no usable fields', () {
      final candidates = buildConnectionRuleCandidates(
        const Metadata(destinationIP: 'not-an-ip', processPath: 'bad,path.exe'),
      );
      expect(candidates, isEmpty);
    });

    test('extracts domain suffix and normalizes rule match content', () {
      expect(extractDomainSuffix(' LOCALHOST '), 'localhost');
      expect(extractDomainSuffix('Example.COM'), 'example.com');
      expect(extractDomainSuffix('a.b.google.com'), 'google.com');

      expect(
        normalizeRuleMatchContent(
          RuleAction.PROCESS_PATH,
          r' C:\Apps\Edge\msedge.exe ',
        ),
        r'c:\apps\edge\msedge.exe',
      );
      expect(
        normalizeRuleMatchContent(RuleAction.DOMAIN, ' Api.Bing.COM '),
        'api.bing.com',
      );
      expect(
        normalizeRuleMatchContent(RuleAction.IP_CIDR, ' 1.1.1.0/24 '),
        '1.1.1.0/24',
      );
    });
  });

  group('Local rule matching and subscription protection', () {
    test(
      'matches real local Rule by action and payload without using ruleIndex',
      () {
        const localRule = Rule(
          id: 8801,
          ruleAction: RuleAction.DOMAIN_SUFFIX,
          content: 'bing.com',
          ruleTarget: 'DIRECT',
          order: 'a0',
        );
        final matched = findMatchedLocalRule(
          trackerInfo: _buildTracker(
            host: 'www.bing.com',
            rule: 'DomainSuffix',
            rulePayload: 'BING.COM',
            ruleIndex: 99,
          ),
          profileRules: const [localRule],
          globalRules: const [],
          supportsGlobalRules: true,
        );

        expect(matched, isNotNull);
        expect(matched!.scope, ConnectionRuleScope.profile);
        expect(matched.rule.id, 8801);
        expect(matched.rule.order, 'a0');
      },
    );

    test('matches supported rule types across profile and global scopes', () {
      const cases = <(String, RuleAction, String)>[
        ('DomainKeyword', RuleAction.DOMAIN_KEYWORD, 'gemini'),
        ('DomainRegex', RuleAction.DOMAIN_REGEX, r'^www\.bing\.com$'),
        ('IPCIDR', RuleAction.IP_CIDR, '142.250.190.0/24'),
        ('IPCIDR6', RuleAction.IP_CIDR6, '2001:4860::/32'),
        ('ProcessPath', RuleAction.PROCESS_PATH, r'c:/apps/edge/msedge.exe'),
        ('ProcessName', RuleAction.PROCESS_NAME, 'msedge.exe'),
      ];

      for (final (rawName, action, payload) in cases) {
        final rule = Rule(
          id: 7000 + action.index,
          ruleAction: action,
          content: action == RuleAction.PROCESS_PATH
              ? r'C:\Apps\Edge\msedge.exe'
              : payload,
          ruleTarget: 'NodeGroup',
        );
        final matched = findMatchedLocalRule(
          trackerInfo: _buildTracker(rule: rawName, rulePayload: payload),
          profileRules: const [],
          globalRules: [rule],
          supportsGlobalRules: true,
        );
        expect(matched?.scope, ConnectionRuleScope.global);
        expect(matched?.rule.id, rule.id);
      }

      final emptyPayload = findMatchedLocalRule(
        trackerInfo: _buildTracker(rule: 'Domain', rulePayload: '   '),
        profileRules: const [
          Rule(id: 1, ruleAction: RuleAction.DOMAIN, content: ''),
        ],
        globalRules: const [],
        supportsGlobalRules: true,
      );
      expect(emptyPayload, isNull);
    });

    test(
      'returns null for subscription rules, RULE-SET, or MATCH even when ruleIndex is present',
      () {
        final matched = findMatchedLocalRule(
          trackerInfo: _buildTracker(
            host: 'www.bing.com',
            rule: 'RuleSet',
            rulePayload: 'cn_domains',
            ruleIndex: 1,
          ),
          profileRules: const [],
          globalRules: const [],
          supportsGlobalRules: true,
        );
        expect(matched, isNull);
      },
    );

    test(
      'allows both profile and global scopes for custom and normal profiles',
      () {
        const customProfile = Profile(
          id: 5,
          type: ProfileType.custom,
          autoUpdateDuration: Duration.zero,
        );
        const normalProfile = Profile(
          id: 6,
          type: ProfileType.url,
          autoUpdateDuration: Duration.zero,
        );

        expect(availableRuleScopes(null), const [ConnectionRuleScope.global]);
        expect(availableRuleScopes(customProfile), const [
          ConnectionRuleScope.profile,
          ConnectionRuleScope.session,
          ConnectionRuleScope.global,
        ]);
        expect(availableRuleScopes(normalProfile), const [
          ConnectionRuleScope.profile,
          ConnectionRuleScope.session,
          ConnectionRuleScope.global,
        ]);

        const globalRule = Rule(
          id: 8802,
          ruleAction: RuleAction.DOMAIN,
          content: 'example.com',
          ruleTarget: 'DIRECT',
        );
        final matched = findMatchedLocalRule(
          trackerInfo: _buildTracker(
            host: 'example.com',
            rule: 'Domain',
            rulePayload: 'example.com',
          ),
          profileRules: const [],
          globalRules: const [globalRule],
          supportsGlobalRules: false,
        );
        expect(matched, isNull);
      },
    );

    test(
      'finds the local rule a connection falls under when the Core named a subscription rule',
      () {
        const localRule = Rule(
          id: 9001,
          ruleAction: RuleAction.DOMAIN_SUFFIX,
          content: 'example.com',
          ruleTarget: 'DIRECT',
        );
        final matched = findMatchedLocalRule(
          trackerInfo: _buildTracker(
            host: 'api.example.com',
            rule: 'RuleSet',
            rulePayload: 'cn_domains',
          ),
          profileRules: const [localRule],
          globalRules: const [],
          supportsGlobalRules: true,
        );

        expect(
          matched?.rule.id,
          9001,
          reason:
              'the rule governs this connection however the Core matched it',
        );
        expect(matched?.scope, ConnectionRuleScope.profile);
      },
    );

    test('matches a rule by the address and the process it covers', () {
      final cidr = findMatchedLocalRule(
        trackerInfo: _buildTracker(
          destinationIP: '142.250.190.14',
          rule: 'Match',
        ),
        profileRules: const [
          Rule(
            id: 9002,
            ruleAction: RuleAction.IP_CIDR,
            content: '142.250.190.0/24',
          ),
        ],
        globalRules: const [],
        supportsGlobalRules: true,
      );
      expect(cidr?.rule.id, 9002);

      final process = findMatchedLocalRule(
        trackerInfo: _buildTracker(
          processPath: r'C:\Apps\Edge\msedge.exe',
          rule: 'Match',
        ),
        profileRules: const [
          Rule(
            id: 9003,
            ruleAction: RuleAction.PROCESS_PATH,
            content: r'c:\apps\edge\msedge.exe',
          ),
        ],
        globalRules: const [],
        supportsGlobalRules: true,
      );
      expect(process?.rule.id, 9003);
    });

    test('keeps the Core rule key ahead of a wider local condition', () {
      const exact = Rule(
        id: 9004,
        ruleAction: RuleAction.DOMAIN,
        content: 'api.example.com',
      );
      const wider = Rule(
        id: 9005,
        ruleAction: RuleAction.DOMAIN_SUFFIX,
        content: 'example.com',
      );

      final matched = findMatchedLocalRule(
        trackerInfo: _buildTracker(
          host: 'api.example.com',
          rule: 'Domain',
          rulePayload: 'api.example.com',
        ),
        profileRules: const [wider, exact],
        globalRules: const [],
        supportsGlobalRules: true,
      );

      expect(matched?.rule.id, 9004);
    });

    test('a rule for this run outranks the profile rule it overrides', () {
      const profileRule = Rule(
        id: 9010,
        ruleAction: RuleAction.DOMAIN,
        content: 'ads.example.com',
        ruleTarget: 'DIRECT',
      );
      const sessionRule = Rule(
        id: 9011,
        ruleAction: RuleAction.DOMAIN,
        content: 'ads.example.com',
        ruleTarget: 'REJECT',
      );

      final matched = findMatchedLocalRule(
        trackerInfo: _buildTracker(host: 'ads.example.com'),
        profileRules: const [profileRule],
        globalRules: const [],
        sessionRules: const [sessionRule],
      );

      expect(matched?.rule.id, 9011);
      expect(matched?.scope, ConnectionRuleScope.session);
    });

    test('matches nothing when no local condition covers the connection', () {
      final matched = findMatchedLocalRule(
        trackerInfo: _buildTracker(host: 'api.other.com', rule: 'Match'),
        profileRules: const [
          Rule(
            id: 9006,
            ruleAction: RuleAction.DOMAIN_SUFFIX,
            content: 'example.com',
          ),
        ],
        globalRules: const [],
        supportsGlobalRules: true,
      );

      expect(matched, isNull);
    });
  });

  group('Rule conflict and precedence checks', () {
    const metadata = Metadata(
      host: 'gemini.google.com',
      processPath: r'C:\Apps\Edge\msedge.exe',
    );

    test('detects exact duplicate and same-condition different-target', () {
      const existing = Rule(
        id: 10,
        ruleAction: RuleAction.DOMAIN,
        content: 'gemini.google.com',
        ruleTarget: 'DIRECT',
      );

      final duplicate = evaluateRuleConflicts(
        candidate: const Rule(
          id: 11,
          ruleAction: RuleAction.DOMAIN,
          content: 'gemini.google.com',
          ruleTarget: 'DIRECT',
        ),
        targetScope: ConnectionRuleScope.profile,
        profileRules: const [existing],
        globalRules: const [],
        supportsGlobalRules: true,
        metadata: metadata,
        l: _en,
      );
      expect(duplicate.isExactDuplicate, isTrue);
      expect(duplicate.hasConflict, isTrue);

      final editedSelf = evaluateRuleConflicts(
        candidate: const Rule(
          id: 10,
          ruleAction: RuleAction.DOMAIN,
          content: 'gemini.google.com',
          ruleTarget: 'DIRECT',
        ),
        targetScope: ConnectionRuleScope.profile,
        profileRules: const [existing],
        globalRules: const [],
        supportsGlobalRules: true,
        metadata: metadata,
        l: _en,
        editingRuleId: 10,
      );
      expect(editedSelf.hasConflict, isFalse);

      final differentTarget = evaluateRuleConflicts(
        candidate: const Rule(
          id: 12,
          ruleAction: RuleAction.DOMAIN,
          content: 'gemini.google.com',
          ruleTarget: 'NodeGroup',
        ),
        targetScope: ConnectionRuleScope.profile,
        profileRules: const [existing],
        globalRules: const [],
        supportsGlobalRules: true,
        metadata: metadata,
        l: _en,
      );
      expect(differentTarget.isExactDuplicate, isFalse);
      expect(differentTarget.sameConditionRule?.id, 10);
      expect(differentTarget.hasConflict, isTrue);
    });

    test(
      'warns when global rule is shadowed by profile rule or PROCESS-PATH rule',
      () {
        const profileDomain = Rule(
          id: 20,
          ruleAction: RuleAction.DOMAIN,
          content: 'gemini.google.com',
          ruleTarget: 'DIRECT',
        );
        const processRule = Rule(
          id: 21,
          ruleAction: RuleAction.PROCESS_PATH,
          content: r'C:\Apps\Edge\msedge.exe',
          ruleTarget: 'DIRECT',
        );

        final report = evaluateRuleConflicts(
          candidate: const Rule(
            id: 22,
            ruleAction: RuleAction.DOMAIN,
            content: 'gemini.google.com',
            ruleTarget: 'NodeGroup',
          ),
          targetScope: ConnectionRuleScope.global,
          profileRules: const [profileDomain],
          globalRules: const [processRule],
          supportsGlobalRules: true,
          metadata: metadata,
          l: _zh,
        );

        expect(report.warnings.length, 2);
        expect(report.hasConflict, isTrue);
      },
    );

    test(
      'warns when profile rule overrides global rule or candidate is PROCESS-PATH',
      () {
        const globalRule = Rule(
          id: 30,
          ruleAction: RuleAction.DOMAIN,
          content: 'gemini.google.com',
          ruleTarget: 'DIRECT',
        );

        final overrideWarning = evaluateRuleConflicts(
          candidate: const Rule(
            id: 31,
            ruleAction: RuleAction.DOMAIN,
            content: 'gemini.google.com',
            ruleTarget: 'NodeGroup',
          ),
          targetScope: ConnectionRuleScope.profile,
          profileRules: const [],
          globalRules: const [globalRule],
          supportsGlobalRules: true,
          metadata: metadata,
          l: _en,
        );
        expect(overrideWarning.warnings.length, 1);

        final processWarning = evaluateRuleConflicts(
          candidate: const Rule(
            id: 32,
            ruleAction: RuleAction.PROCESS_PATH,
            content: r'C:\Apps\Edge\msedge.exe',
            ruleTarget: 'DIRECT',
          ),
          targetScope: ConnectionRuleScope.profile,
          profileRules: const [],
          globalRules: const [globalRule],
          supportsGlobalRules: false,
          metadata: metadata,
          l: _zh,
        );
        expect(processWarning.warnings.length, 1);
      },
    );
  });

  group('TrackerInfoHeader detail menu and openConnectionRuleFlow', () {
    testWidgets(
      'shows rule creation entry in connection detail menu and edit entry when local rule matched',
      (tester) async {
        const profile = Profile(
          id: 1,
          type: ProfileType.url,
          autoUpdateDuration: Duration.zero,
        );
        const matchedRule = Rule(
          id: 901,
          ruleAction: RuleAction.DOMAIN_SUFFIX,
          content: 'bing.com',
          ruleTarget: 'DIRECT',
          order: 'a0',
        );
        final tracker = _buildTracker(
          host: 'www.bing.com',
          destinationIP: '204.79.197.200',
          process: 'msedge.exe',
          processPath: r'C:\Apps\Edge\msedge.exe',
          rule: 'DomainSuffix',
          rulePayload: 'bing.com',
        );

        await tester.pumpWidget(
          TestApp(
            wrapInProviderScope: true,
            overrides: [
              currentProfileProvider.overrideWith((ref) => profile),
              profileRulesProvider(
                1,
              ).overrideWith(() => _FakeProfileRules(const [matchedRule])),
              globalRulesProvider.overrideWith(
                () => _FakeGlobalRules(const <Rule>[]),
              ),
            ],
            homeBuilder: (child) => HostScaffold(body: child),
            child: TrackerInfoHeader(trackerInfo: tracker),
          ),
        );
        await tester.pumpAndSettle();

        final menuButton = find.byType(DetailMenuButton);
        expect(menuButton, findsOneWidget);
        await tester.tap(menuButton);
        await tester.pumpAndSettle();

        expect(find.text('Edit matched rule'), findsOneWidget);
        expect(find.text('Delete matched rule'), findsOneWidget);
        expect(find.text('Create rule from connection'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets('deletes the matched local rule from the scope that owns it', (
      tester,
    ) async {
      const profile = Profile(
        id: 1,
        type: ProfileType.url,
        autoUpdateDuration: Duration.zero,
      );
      const matchedRule = Rule(
        id: 902,
        ruleAction: RuleAction.DOMAIN_SUFFIX,
        content: 'bing.com',
        ruleTarget: 'DIRECT',
        order: 'a0',
      );
      final fakeProfileRules = _FakeProfileRules(const [matchedRule]);
      final tracker = _buildTracker(
        host: 'www.bing.com',
        rule: 'DomainSuffix',
        rulePayload: 'bing.com',
      );

      await tester.pumpWidget(
        TestApp(
          wrapInProviderScope: true,
          overrides: [
            currentProfileProvider.overrideWith((ref) => profile),
            profileRulesProvider(1).overrideWith(() => fakeProfileRules),
            globalRulesProvider.overrideWith(
              () => _FakeGlobalRules(const <Rule>[]),
            ),
          ],
          homeBuilder: (child) => HostScaffold(body: child),
          child: TrackerInfoHeader(trackerInfo: tracker),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byType(DetailMenuButton));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete matched rule'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();

      expect(fakeProfileRules.value, isEmpty);

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'shows warning banner and returns early when metadata has no candidates',
      (tester) async {
        final fakeGlobal = _FakeGlobalRules(const <Rule>[]);
        await tester.pumpWidget(
          TestApp(
            wrapInProviderScope: true,
            overrides: [
              viewSizeProvider.overrideWithBuild(
                (_, _) => const Size(1200, 800),
              ),
              currentProfileProvider.overrideWith(
                (ref) => const Profile(
                  id: 1,
                  type: ProfileType.url,
                  autoUpdateDuration: Duration.zero,
                ),
              ),
              profileRulesProvider(
                1,
              ).overrideWith(() => _FakeProfileRules(const <Rule>[])),
              globalRulesProvider.overrideWith(() => fakeGlobal),
            ],
            child: Consumer(
              builder: (context, ref, _) {
                ref.watch(profileRulesProvider(1));
                ref.watch(globalRulesProvider);
                return FilledButton(
                  onPressed: () =>
                      openConnectionRuleFlow(context, ref, _buildTracker()),
                  child: const Text('open'),
                );
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();

        expect(find.byType(RuleForm), findsNothing);
        expect(fakeGlobal.saved, isEmpty);

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'creates custom profile rule via setup sheet, saves, triggers reload, and reopens the active connection',
      (tester) async {
        const customProfile = Profile(
          id: 42,
          type: ProfileType.custom,
          autoUpdateDuration: Duration.zero,
        );
        final fakeProfile = _FakeProfileRules(const <Rule>[]);
        final fakeGlobal = _FakeGlobalRules(const <Rule>[]);
        final fakeSetup = _FakeSetupAction();
        var closedCount = 0;

        await tester.pumpWidget(
          TestApp(
            wrapInProviderScope: true,
            overrides: [
              viewSizeProvider.overrideWithBuild(
                (_, _) => const Size(1200, 800),
              ),
              currentProfileProvider.overrideWith((ref) => customProfile),
              profileRulesProvider(42).overrideWith(() => fakeProfile),
              globalRulesProvider.overrideWith(() => fakeGlobal),
              setupActionProvider.overrideWith(() => fakeSetup),
            ],
            child: Consumer(
              builder: (context, ref, _) {
                ref.watch(profileRulesProvider(42));
                ref.watch(globalRulesProvider);
                ref.watch(setupActionProvider);
                return FilledButton(
                  onPressed: () => openConnectionRuleFlow(
                    context,
                    ref,
                    _buildTracker(
                      host: 'api.example.com',
                      destinationIP: '1.2.3.4',
                      processPath: r'C:\Apps\Demo\demo.exe',
                    ),
                    onCloseConnection: () => closedCount++,
                  ),
                  child: const Text('create'),
                );
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('create'));
        await tester.pumpAndSettle();

        expect(find.text('Create Rule from Connection'), findsOneWidget);
        final l10n = currentAppLocalizations;
        await tester.tap(find.byTooltip(l10n.save));
        await tester.pumpAndSettle();

        expect(find.byType(RuleForm), findsOneWidget);
        await tester.tap(find.widgetWithText(TextButton, l10n.save));
        await tester.pumpAndSettle();

        expect(fakeProfile.saved.length, 1);
        expect(fakeProfile.saved.single.ruleAction, RuleAction.DOMAIN);
        expect(fakeProfile.saved.single.content, 'api.example.com');
        expect(fakeSetup.debounceCount, 1);

        expect(find.text('Apply to Active Connection?'), findsNothing);
        expect(closedCount, 1);

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets('a rule for this run is kept out of the database', (
      tester,
    ) async {
      const profile = Profile(
        id: 23,
        type: ProfileType.url,
        autoUpdateDuration: Duration.zero,
      );
      final fakeProfile = _FakeProfileRules(const <Rule>[]);
      final fakeGlobal = _FakeGlobalRules(const <Rule>[]);

      await tester.pumpWidget(
        TestApp(
          wrapInProviderScope: true,
          overrides: [
            viewSizeProvider.overrideWithBuild((_, _) => const Size(1200, 800)),
            currentProfileProvider.overrideWith((ref) => profile),
            profileRulesProvider(23).overrideWith(() => fakeProfile),
            globalRulesProvider.overrideWith(() => fakeGlobal),
          ],
          child: Consumer(
            builder: (context, ref, _) {
              ref.watch(profileRulesProvider(23));
              ref.watch(globalRulesProvider);
              final count = ref.watch(sessionRulesProvider).length;
              return Column(
                children: [
                  Text('session $count'),
                  FilledButton(
                    onPressed: () => openConnectionRuleFlow(
                      context,
                      ref,
                      _buildTracker(host: 'api.example.com'),
                    ),
                    child: const Text('create'),
                  ),
                ],
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('create'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Rule Scope'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('This run').last);
      await tester.pumpAndSettle();

      final l10n = currentAppLocalizations;
      await tester.tap(find.byTooltip(l10n.save));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, l10n.save));
      await tester.pumpAndSettle();

      expect(find.text('session 1'), findsOneWidget);
      expect(fakeProfile.saved, isEmpty);
      expect(fakeGlobal.saved, isEmpty);

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'handles exact duplicate, overwrite confirmation, and precedence warning in global scope',
      (tester) async {
        const profile = Profile(
          id: 7,
          type: ProfileType.url,
          autoUpdateDuration: Duration.zero,
        );
        const existingGlobal = Rule(
          id: 501,
          ruleAction: RuleAction.DOMAIN,
          content: 'gemini.google.com',
          ruleTarget: 'DIRECT',
          order: 'a0',
        );
        const profileRule = Rule(
          id: 502,
          ruleAction: RuleAction.DOMAIN,
          content: 'gemini.google.com',
          ruleTarget: 'REJECT',
        );
        final fakeProfile = _FakeProfileRules(const [profileRule]);
        final fakeGlobal = _FakeGlobalRules(const [existingGlobal]);

        await tester.pumpWidget(
          TestApp(
            wrapInProviderScope: true,
            overrides: [
              viewSizeProvider.overrideWithBuild(
                (_, _) => const Size(1200, 800),
              ),
              currentProfileProvider.overrideWith((ref) => profile),
              profileRulesProvider(7).overrideWith(() => fakeProfile),
              globalRulesProvider.overrideWith(() => fakeGlobal),
            ],
            child: Consumer(
              builder: (context, ref, _) {
                ref.watch(profileRulesProvider(7));
                ref.watch(globalRulesProvider);
                return FilledButton(
                  onPressed: () => openConnectionRuleFlow(
                    context,
                    ref,
                    _buildTracker(
                      host: 'gemini.google.com',
                      processPath: r'C:\Apps\Edge\msedge.exe',
                    ),
                    matchedLocalRule: const MatchedLocalRule(
                      rule: Rule(
                        id: 999,
                        ruleAction: RuleAction.DOMAIN,
                        content: 'gemini.google.com',
                        ruleTarget: 'DIRECT',
                      ),
                      scope: ConnectionRuleScope.global,
                    ),
                  ),
                  child: const Text('edit'),
                );
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('edit'));
        await tester.pumpAndSettle();
        final l10n = currentAppLocalizations;
        await tester.tap(find.widgetWithText(TextButton, l10n.save));
        await tester.pumpAndSettle();
        expect(fakeGlobal.saved, isEmpty);

        await tester.tap(find.text('edit'));
        await tester.pumpAndSettle();
        await tester.tap(find.text(l10n.splitStrategy));
        await tester.pumpAndSettle();
        await tester.tap(find.text('REJECT').last);
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(TextButton, l10n.save));
        await tester.pumpAndSettle();

        expect(find.text('Matching Condition Exists'), findsOneWidget);
        await tester.tap(find.text('Overwrite'));
        await tester.pumpAndSettle();

        expect(find.text('Rule Precedence Warning'), findsOneWidget);
        await tester.tap(find.text('Save Anyway'));
        await tester.pumpAndSettle();

        expect(fakeGlobal.saved.length, 1);
        expect(fakeGlobal.saved.single.id, 501);
        expect(fakeGlobal.saved.single.order, 'a0');
        expect(fakeGlobal.saved.single.ruleTarget, 'REJECT');

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'supports selecting PROCESS-PATH candidate and global scope in setup sheet',
      (tester) async {
        const profile = Profile(
          id: 8,
          type: ProfileType.url,
          autoUpdateDuration: Duration.zero,
        );
        final fakeProfile = _FakeProfileRules(const <Rule>[]);
        final fakeGlobal = _FakeGlobalRules(const <Rule>[]);

        await tester.pumpWidget(
          TestApp(
            wrapInProviderScope: true,
            overrides: [
              viewSizeProvider.overrideWithBuild(
                (_, _) => const Size(1200, 800),
              ),
              currentProfileProvider.overrideWith((ref) => profile),
              profileRulesProvider(8).overrideWith(() => fakeProfile),
              globalRulesProvider.overrideWith(() => fakeGlobal),
            ],
            child: Consumer(
              builder: (context, ref, _) {
                ref.watch(profileRulesProvider(8));
                ref.watch(globalRulesProvider);
                return FilledButton(
                  onPressed: () => openConnectionRuleFlow(
                    context,
                    ref,
                    _buildTracker(
                      host: 'bing.com',
                      processPath: r'C:\Apps\Edge\msedge.exe',
                      closedAt: DateTime(2026, 11, 30, 0, 1),
                    ),
                  ),
                  child: const Text('open'),
                );
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('Rule Type'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('PROCESS-PATH (entire process)'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('Rule Scope'));
        await tester.pumpAndSettle();
        // The selected value and the option both render this label.
        await tester.tap(find.text('Global rules').last);
        await tester.pumpAndSettle();

        final l10n = currentAppLocalizations;
        await tester.tap(find.byTooltip(l10n.save));
        await tester.pumpAndSettle();

        expect(find.byType(RuleForm), findsOneWidget);
        await tester.tap(find.widgetWithText(TextButton, l10n.save));
        await tester.pumpAndSettle();

        expect(find.text('Rule Precedence Warning'), findsOneWidget);
        await tester.tap(find.text('Save Anyway'));
        await tester.pumpAndSettle();

        expect(fakeGlobal.saved.length, 1);
        expect(fakeGlobal.saved.single.ruleAction, RuleAction.PROCESS_PATH);
        expect(fakeGlobal.saved.single.content, r'C:\Apps\Edge\msedge.exe');

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  });

  group('Local rule section on a connection', () {
    const profile = Profile(
      id: 9,
      type: ProfileType.url,
      autoUpdateDuration: Duration.zero,
    );

    Future<void> pumpSection(
      WidgetTester tester, {
      required TrackerInfo tracker,
      required List<Rule> profileRules,
      required List<Rule> globalRules,
      List<int> disabled = const <int>[],
    }) async {
      await tester.pumpWidget(
        TestApp(
          wrapInProviderScope: true,
          overrides: [
            currentProfileProvider.overrideWith((ref) => profile),
            currentProfileIdProvider.overrideWithBuild((_, _) => profile.id),
            profileRulesProvider(
              profile.id,
            ).overrideWith(() => _FakeProfileRules(profileRules)),
            globalRulesProvider.overrideWith(
              () => _FakeGlobalRules(globalRules),
            ),
            profileDisabledRuleIdsProvider(
              profile.id,
            ).overrideWith(() => _FakeDisabledRuleIds(disabled)),
          ],
          homeBuilder: (child) => HostScaffold(body: child),
          child: SingleChildScrollView(
            child: TrackerLocalRuleSection(trackerInfo: tracker),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('reads back the profile rule the connection falls under', (
      tester,
    ) async {
      const rule = Rule(
        id: 11,
        ruleAction: RuleAction.DOMAIN_SUFFIX,
        content: 'bing.com',
        ruleTarget: 'DIRECT',
        order: 'a0',
      );
      await pumpSection(
        tester,
        tracker: _buildTracker(host: 'www.bing.com'),
        profileRules: const [rule],
        globalRules: const <Rule>[],
      );

      expect(find.text('Local rule'), findsOneWidget);
      expect(find.text('DOMAIN-SUFFIX,bing.com,DIRECT'), findsOneWidget);
      expect(find.text('Current profile rules'), findsOneWidget);
      expect(find.text('Edit matched rule'), findsOneWidget);
      expect(find.text('Delete matched rule'), findsOneWidget);
      expect(find.byType(Switch), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('offers a switch only for a global rule, and it disables it', (
      tester,
    ) async {
      const rule = Rule(
        id: 12,
        ruleAction: RuleAction.DOMAIN,
        content: 'ads.example.com',
        ruleTarget: 'REJECT',
        order: 'a0',
      );
      final disabled = _FakeDisabledRuleIds();
      await tester.pumpWidget(
        TestApp(
          wrapInProviderScope: true,
          overrides: [
            currentProfileProvider.overrideWith((ref) => profile),
            currentProfileIdProvider.overrideWithBuild((_, _) => profile.id),
            profileRulesProvider(
              profile.id,
            ).overrideWith(() => _FakeProfileRules(const <Rule>[])),
            globalRulesProvider.overrideWith(
              () => _FakeGlobalRules(const [rule]),
            ),
            profileDisabledRuleIdsProvider(
              profile.id,
            ).overrideWith(() => disabled),
          ],
          homeBuilder: (child) => HostScaffold(body: child),
          child: SingleChildScrollView(
            child: TrackerLocalRuleSection(
              trackerInfo: _buildTracker(host: 'ads.example.com'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Global rules'), findsOneWidget);
      expect(find.text('DOMAIN,ads.example.com,REJECT'), findsOneWidget);
      await tester.tap(find.byType(Switch));
      await tester.pumpAndSettle();

      expect(disabled.value, [rule.id]);
      expect(find.text('Local rule'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('stays out of the way when no local rule matches', (
      tester,
    ) async {
      await pumpSection(
        tester,
        tracker: _buildTracker(host: 'www.bing.com'),
        profileRules: const <Rule>[],
        globalRules: const <Rule>[],
      );

      expect(find.text('Local rule'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
