import 'dart:async';

import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/features/connection/tracker_rule_helper.dart';
import 'package:fl_clash/features/connection/tracker_selection.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/host_scaffold.dart';
import '../../helpers/test_app.dart';

class _FakeGlobalRules extends GlobalRules {
  _FakeGlobalRules(this.initial);

  final List<Rule> initial;

  @override
  Stream<List<Rule>> build() => Stream.value(initial);

  @override
  void optimistic(List<Rule> next, FutureOr<void> Function() action) {
    value = next;
  }
}

class _FakeProfileRules extends ProfileRules {
  _FakeProfileRules(this.initial);

  final List<Rule> initial;

  @override
  Stream<List<Rule>> build(int profileId) => Stream.value(initial);

  @override
  void optimistic(List<Rule> next, FutureOr<void> Function() action) {
    value = next;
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
}) {
  return TrackerInfo(
    id: 'conn-1',
    start: DateTime(2026, 11, 30),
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

        expect(
          candidates.map((c) => c.action).toList(),
          const [
            RuleAction.DOMAIN,
            RuleAction.DOMAIN_SUFFIX,
            RuleAction.IP_CIDR,
            RuleAction.PROCESS_PATH,
          ],
        );
        expect(candidates[0].content, 'gemini.google.com');
        expect(candidates[0].isProcessWide, isFalse);
        expect(candidates[1].content, 'google.com');
        expect(candidates[2].content, '142.250.190.46/32');
        expect(candidates[2].noResolve, isTrue);
        expect(candidates[3].content, r'C:\Program Files\Chrome\chrome.exe');
        expect(candidates[3].isProcessWide, isTrue);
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
      'restricts custom profiles to profile scope and ignores globalRules',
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

        expect(availableRuleScopes(customProfile), const [
          ConnectionRuleScope.profile,
        ]);
        expect(availableRuleScopes(normalProfile), const [
          ConnectionRuleScope.profile,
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
        isZh: false,
      );
      expect(duplicate.isExactDuplicate, isTrue);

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
        isZh: false,
      );
      expect(differentTarget.isExactDuplicate, isFalse);
      expect(differentTarget.sameConditionRule?.id, 10);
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
          isZh: false,
        );

        expect(report.warnings.length, 2);
      },
    );
  });

  group('TrackerInfoHeader detail menu rule entry', () {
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
              profileRulesProvider(1).overrideWith(
                () => _FakeProfileRules(const [matchedRule]),
              ),
              globalRulesProvider.overrideWith(
                () => _FakeGlobalRules(const <Rule>[]),
              ),
            ],
            homeBuilder: (child) => HostScaffold(body: child),
            child: TrackerInfoHeader(trackerInfo: tracker),
          ),
        );
        await tester.pump();

        final menuButton = find.byType(DetailMenuButton);
        expect(menuButton, findsOneWidget);
        await tester.tap(menuButton);
        await tester.pumpAndSettle();

        expect(find.text('Edit matched rule'), findsOneWidget);
        expect(find.text('Create rule from connection'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  });
}
