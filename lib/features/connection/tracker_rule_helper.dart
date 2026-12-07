import 'dart:async';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/features/form/form.dart';
import 'package:fl_clash/l10n/l10n.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/views/app_proxy/app_proxy_models.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Ordered by precedence: a rule of an earlier scope outranks a later one.
enum ConnectionRuleScope { session, profile, global }

class ConnectionRuleCandidate {
  const ConnectionRuleCandidate({
    required this.action,
    required this.content,
    this.noResolve = false,
    this.isProcessWide = false,
  });

  final RuleAction action;
  final String content;
  final bool noResolve;
  final bool isProcessWide;

  Rule toPrefilledRule() => Rule(
    id: snowflake.id,
    ruleAction: action,
    content: content,
    noResolve: noResolve,
    ruleTarget: action == RuleAction.PROCESS_PATH
        ? appProxyLogicalExitTarget
        : null,
    customExit: action == RuleAction.PROCESS_PATH,
  );
}

class MatchedLocalRule {
  const MatchedLocalRule({required this.rule, required this.scope});

  final Rule rule;
  final ConnectionRuleScope scope;
}

class RuleConflictReport {
  const RuleConflictReport({
    required this.isExactDuplicate,
    this.sameConditionRule,
    this.sameConditionScope,
    this.warnings = const <String>[],
  });

  final bool isExactDuplicate;
  final Rule? sameConditionRule;
  final ConnectionRuleScope? sameConditionScope;
  final List<String> warnings;

  bool get hasConflict =>
      isExactDuplicate || sameConditionRule != null || warnings.isNotEmpty;
}

String extractDomainSuffix(String host) {
  final cleaned = host.trim().toLowerCase();
  final parts = cleaned.split('.').where((p) => p.isNotEmpty).toList();
  if (parts.length <= 2) {
    return cleaned;
  }
  return parts.sublist(parts.length - 2).join('.');
}

List<ConnectionRuleCandidate> buildConnectionRuleCandidates(Metadata metadata) {
  final candidates = <ConnectionRuleCandidate>[];
  final host = metadata.host.trim();
  if (host.isNotEmpty) {
    candidates.add(
      ConnectionRuleCandidate(action: RuleAction.DOMAIN, content: host),
    );
    candidates.add(
      ConnectionRuleCandidate(
        action: RuleAction.DOMAIN_SUFFIX,
        content: extractDomainSuffix(host),
      ),
    );
  }

  final rawIp = metadata.destinationIP.trim();
  final parsedIp = rawIp.isEmpty ? null : InternetAddress.tryParse(rawIp);
  if (parsedIp != null) {
    final prefix = parsedIp.type == InternetAddressType.IPv6 ? 128 : 32;
    candidates.add(
      ConnectionRuleCandidate(
        action: RuleAction.IP_CIDR,
        content: '${parsedIp.address}/$prefix',
        noResolve: true,
      ),
    );
  }

  final processPath = metadata.processPath.trim();
  if (processPath.isNotEmpty && !processPath.contains(',')) {
    candidates.add(
      ConnectionRuleCandidate(
        action: RuleAction.PROCESS_PATH,
        content: processPath,
        isProcessWide: true,
      ),
    );
  }

  return candidates;
}

String normalizeRuleMatchContent(RuleAction action, String content) {
  final trimmed = content.trim();
  if (action == RuleAction.PROCESS_PATH) {
    return normalizeWindowsExecutablePath(trimmed);
  }
  if (action == RuleAction.DOMAIN || action == RuleAction.DOMAIN_SUFFIX) {
    return trimmed.toLowerCase();
  }
  return trimmed;
}

RuleAction? _ruleActionFromTrackerName(String rule) {
  final normalized = rule.trim().toLowerCase().replaceAll(RegExp('[_-]'), '');
  return switch (normalized) {
    'domain' => RuleAction.DOMAIN,
    'domainsuffix' => RuleAction.DOMAIN_SUFFIX,
    'domainkeyword' => RuleAction.DOMAIN_KEYWORD,
    'domainregex' => RuleAction.DOMAIN_REGEX,
    'ipcidr' => RuleAction.IP_CIDR,
    'ipcidr6' => RuleAction.IP_CIDR6,
    'processpath' => RuleAction.PROCESS_PATH,
    'processname' => RuleAction.PROCESS_NAME,
    _ => null,
  };
}

/// Whether [rule] itself covers the connection's host, address or process.
///
/// The Core reports the rule that matched when the connection was made, which
/// for most connections is a subscription rule. Reading the local rules here
/// instead finds a rule made from a connection on every connection it governs,
/// not only on the one it was made from.
bool localRuleMatchesMetadata(Rule rule, Metadata metadata) {
  final content = (rule.content ?? '').trim();
  if (content.isEmpty) {
    return false;
  }
  final host = metadata.host.trim().toLowerCase();
  switch (rule.ruleAction) {
    case RuleAction.DOMAIN:
      return host.isNotEmpty && host == content.toLowerCase();
    case RuleAction.DOMAIN_SUFFIX:
      final suffix = content.toLowerCase();
      return host.isNotEmpty && (host == suffix || host.endsWith('.$suffix'));
    case RuleAction.DOMAIN_KEYWORD:
      return host.isNotEmpty && host.contains(content.toLowerCase());
    case RuleAction.DOMAIN_REGEX:
      try {
        return host.isNotEmpty &&
            RegExp(content, caseSensitive: false).hasMatch(host);
      } on FormatException {
        return false;
      }
    case RuleAction.IP_CIDR:
    case RuleAction.IP_CIDR6:
      return cidrContains(content, metadata.destinationIP.trim());
    case RuleAction.PROCESS_PATH:
      final path = normalizeWindowsExecutablePath(metadata.processPath.trim());
      return path.isNotEmpty && path == normalizeWindowsExecutablePath(content);
    case RuleAction.PROCESS_NAME:
      final process = metadata.process.trim().toLowerCase();
      return process.isNotEmpty && process == content.toLowerCase();
    case _:
      return false;
  }
}

MatchedLocalRule? findMatchedLocalRule({
  required TrackerInfo trackerInfo,
  required List<Rule> profileRules,
  required List<Rule> globalRules,
  List<Rule> sessionRules = const <Rule>[],
  bool supportsGlobalRules = true,
}) {
  // The order the core matches in: a session rule sits in front of the
  // profile's own added rules, which sit in front of the global ones.
  final scopes = <(ConnectionRuleScope, List<Rule>)>[
    (ConnectionRuleScope.session, sessionRules),
    (ConnectionRuleScope.profile, profileRules),
    if (supportsGlobalRules) (ConnectionRuleScope.global, globalRules),
  ];
  final action = _ruleActionFromTrackerName(trackerInfo.rule);
  final payload = trackerInfo.rulePayload.trim();
  if (action != null && payload.isNotEmpty) {
    final targetKey = normalizeRuleMatchContent(action, payload);
    for (final (scope, rules) in scopes) {
      for (final rule in rules) {
        if (rule.ruleAction == action &&
            normalizeRuleMatchContent(action, rule.content ?? '') ==
                targetKey) {
          return MatchedLocalRule(rule: rule, scope: scope);
        }
      }
    }
  }
  for (final (scope, rules) in scopes) {
    for (final rule in rules) {
      if (localRuleMatchesMetadata(rule, trackerInfo.metadata)) {
        return MatchedLocalRule(rule: rule, scope: scope);
      }
    }
  }
  return null;
}

List<ConnectionRuleScope> availableRuleScopes(Profile? profile) {
  if (profile == null) {
    return const [ConnectionRuleScope.global];
  }
  return const [
    ConnectionRuleScope.profile,
    ConnectionRuleScope.session,
    ConnectionRuleScope.global,
  ];
}

ConnectionRuleScope defaultRuleScopeForCandidate({
  required ConnectionRuleCandidate candidate,
  required List<ConnectionRuleScope> scopes,
}) {
  if (candidate.action == RuleAction.PROCESS_PATH &&
      scopes.contains(ConnectionRuleScope.global)) {
    return ConnectionRuleScope.global;
  }
  return scopes.first;
}

RuleConflictReport evaluateRuleConflicts({
  required Rule candidate,
  required ConnectionRuleScope targetScope,
  required List<Rule> profileRules,
  required List<Rule> globalRules,
  List<Rule> sessionRules = const <Rule>[],
  bool supportsGlobalRules = true,
  required Metadata metadata,
  required AppLocalizations l,
  int? editingRuleId,
}) {
  final key = normalizeRuleMatchContent(
    candidate.ruleAction,
    candidate.content ?? '',
  );
  final target = (candidate.ruleTarget ?? '').trim();
  final targetScopeRules = switch (targetScope) {
    ConnectionRuleScope.profile => profileRules,
    ConnectionRuleScope.global => globalRules,
    ConnectionRuleScope.session => sessionRules,
  };

  Rule? sameConditionRule;
  ConnectionRuleScope? sameConditionScope;
  var isExactDuplicate = false;
  final warnings = <String>[];

  for (final rule in targetScopeRules) {
    if (rule.id == editingRuleId) {
      continue;
    }
    if (rule.ruleAction == candidate.ruleAction &&
        normalizeRuleMatchContent(rule.ruleAction, rule.content ?? '') == key) {
      if ((rule.ruleTarget ?? '').trim() == target &&
          rule.customExit == candidate.customExit) {
        isExactDuplicate = true;
      } else {
        sameConditionRule = rule;
        sameConditionScope = targetScope;
      }
      break;
    }
  }

  if (targetScope == ConnectionRuleScope.global && supportsGlobalRules) {
    for (final rule in profileRules) {
      if (rule.id == editingRuleId) {
        continue;
      }
      if (rule.ruleAction == candidate.ruleAction &&
          normalizeRuleMatchContent(rule.ruleAction, rule.content ?? '') ==
              key) {
        warnings.add(l.ruleWarningProfileShadowsGlobal(rule.rawValue));
        break;
      }
    }
  }

  if (targetScope == ConnectionRuleScope.profile && supportsGlobalRules) {
    for (final rule in globalRules) {
      if (rule.id == editingRuleId) {
        continue;
      }
      if (rule.ruleAction == candidate.ruleAction &&
          normalizeRuleMatchContent(rule.ruleAction, rule.content ?? '') ==
              key &&
          ((rule.ruleTarget ?? '').trim() != target ||
              rule.customExit != candidate.customExit)) {
        warnings.add(l.ruleWarningGlobalOverriddenByProfile(rule.rawValue));
        break;
      }
    }
  }

  final processPath = metadata.processPath.trim();
  final normalizedProcess = processPath.isEmpty
      ? ''
      : normalizeWindowsExecutablePath(processPath);
  final combinedRules = [
    ...sessionRules,
    ...profileRules,
    if (supportsGlobalRules) ...globalRules,
  ];

  if (candidate.ruleAction != RuleAction.PROCESS_PATH &&
      normalizedProcess.isNotEmpty) {
    final shadowingProcessRule = combinedRules.cast<Rule?>().firstWhere(
      (rule) =>
          rule != null &&
          rule.id != editingRuleId &&
          rule.ruleAction == RuleAction.PROCESS_PATH &&
          normalizeWindowsExecutablePath(rule.content ?? '') ==
              normalizedProcess &&
          ((rule.ruleTarget ?? '').trim() != target ||
              rule.customExit != candidate.customExit),
      orElse: () => null,
    );
    if (shadowingProcessRule != null) {
      final inProfile = profileRules.any(
        (r) => r.id == shadowingProcessRule.id,
      );
      final inSession = sessionRules.any(
        (r) => r.id == shadowingProcessRule.id,
      );
      final shadowScope = inSession
          ? ConnectionRuleScope.session
          : inProfile
          ? ConnectionRuleScope.profile
          : ConnectionRuleScope.global;
      if (shadowScope.index <= targetScope.index) {
        warnings.add(
          l.ruleWarningProcessShadows(shadowingProcessRule.rawValue),
        );
      }
    }
  }

  if (candidate.ruleAction == RuleAction.PROCESS_PATH) {
    warnings.add(l.ruleWarningProcessPathScope);
  }

  return RuleConflictReport(
    isExactDuplicate: isExactDuplicate,
    sameConditionRule: sameConditionRule,
    sameConditionScope: sameConditionScope,
    warnings: warnings,
  );
}

Future<void> openConnectionRuleFlow(
  BuildContext context,
  WidgetRef ref,
  TrackerInfo trackerInfo, {
  MatchedLocalRule? matchedLocalRule,
  VoidCallback? onCloseConnection,
}) async {
  final l = context.appLocalizations;
  final profile = ref.read(currentProfileProvider);
  final scopes = availableRuleScopes(profile);
  const supportsGlobal = true;
  final profileRules = profile == null
      ? const <Rule>[]
      : await ref.read(profileRulesProvider(profile.id).future);
  final globalRules = await ref.read(globalRulesProvider.future);
  final sessionRules = ref
      .read(sessionRulesProvider.notifier)
      .rulesOf(profile?.id);
  if (!context.mounted) {
    return;
  }

  Rule? initialRule;
  var targetScope = scopes.first;
  int? editingId;

  if (matchedLocalRule != null) {
    initialRule = matchedLocalRule.rule;
    targetScope = matchedLocalRule.scope;
    editingId = matchedLocalRule.rule.id;
  } else {
    final candidates = buildConnectionRuleCandidates(trackerInfo.metadata);
    if (candidates.isEmpty) {
      dialogs.showBanner(l.noRuleCandidates, level: BannerLevel.warning);
      return;
    }
    final picked = await _pickCandidateAndScope(
      context,
      candidates: candidates,
      scopes: scopes,
    );
    if (picked == null || !context.mounted) {
      return;
    }
    initialRule = picked.candidate.toPrefilledRule();
    targetScope = picked.scope;
  }

  final exits = customExitsOf([
    ...sessionRules,
    ...profileRules,
    ...globalRules,
    if (initialRule.customExit) initialRule,
  ]);

  final groups = ref.read(groupsProvider).map((group) => group.name).toList();
  final edited = await showFormSheet<Rule>(
    context: context,
    builder: (_) => RuleForm(rule: initialRule, exits: exits, groups: groups),
  );
  if (edited == null || !context.mounted) {
    return;
  }

  final report = evaluateRuleConflicts(
    candidate: edited,
    targetScope: targetScope,
    profileRules: profileRules,
    globalRules: globalRules,
    sessionRules: sessionRules,
    supportsGlobalRules: supportsGlobal,
    metadata: trackerInfo.metadata,
    l: l,
    editingRuleId: editingId,
  );

  if (report.isExactDuplicate) {
    dialogs.showBanner(
      l.identicalRuleExists(edited.rawValue),
      level: BannerLevel.info,
    );
    return;
  }

  var ruleToSave = edited;
  if (report.sameConditionRule != null) {
    final existing = report.sameConditionRule!;
    final confirmOverwrite = await dialogs.showMessage(
      title: l.sameConditionRuleTitle,
      message: TextSpan(
        text: l.sameConditionRuleMessage(
          existing.rawValue,
          edited.ruleTarget ?? '',
        ),
      ),
      confirmText: l.overwriteUpdate,
    );
    if (confirmOverwrite != true || !context.mounted) {
      return;
    }
    ruleToSave = edited.copyWith(id: existing.id, order: existing.order);
  }

  if (report.warnings.isNotEmpty) {
    final proceed = await dialogs.showMessage(
      title: l.rulePrecedenceTitle,
      message: TextSpan(text: report.warnings.join('\n\n')),
      confirmText: l.rulePrecedenceContinue,
    );
    if (proceed != true || !context.mounted) {
      return;
    }
  }

  if (targetScope == ConnectionRuleScope.session) {
    ref
        .read(sessionRulesProvider.notifier)
        .put(SessionRule(profileId: profile?.id, rule: ruleToSave));
    if (ref.exists(setupActionProvider)) {
      ref
          .read(setupActionProvider.notifier)
          .applyProfileDebounce(silence: true);
    }
  } else if (targetScope == ConnectionRuleScope.profile && profile != null) {
    ref.read(profileRulesProvider(profile.id).notifier).put(ruleToSave);
    if (profile.type == ProfileType.custom && ref.exists(setupActionProvider)) {
      ref
          .read(setupActionProvider.notifier)
          .applyProfileDebounce(silence: true);
    }
  } else {
    ref.read(globalRulesProvider.notifier).put(ruleToSave);
  }

  final scopeName = switch (targetScope) {
    ConnectionRuleScope.profile => l.currentProfileRules,
    ConnectionRuleScope.session => l.sessionRules,
    ConnectionRuleScope.global => l.globalRules,
  };

  // A rule changes what the next connection under this condition does, so an
  // active one is reopened rather than left on the old rule: the point of
  // making the rule is to see it work, and a dialog asking whether to look
  // is a question without a wrong answer.
  final reconnects = trackerInfo.isActive && onCloseConnection != null;

  dialogs.showBanner(
    reconnects
        ? l.ruleReconnecting(scopeName, ruleToSave.rawValue)
        : l.ruleSaved(scopeName, ruleToSave.rawValue),
    level: BannerLevel.info,
  );

  if (reconnects) {
    onCloseConnection();
  }
}

Future<({ConnectionRuleCandidate candidate, ConnectionRuleScope scope})?>
_pickCandidateAndScope(
  BuildContext context, {
  required List<ConnectionRuleCandidate> candidates,
  required List<ConnectionRuleScope> scopes,
}) {
  return showSheet<
    ({ConnectionRuleCandidate candidate, ConnectionRuleScope scope})
  >(
    context: context,
    builder: (sheetContext) =>
        _ConnectionRuleSetupSheet(candidates: candidates, scopes: scopes),
  );
}

class _ConnectionRuleSetupSheet extends StatefulWidget {
  const _ConnectionRuleSetupSheet({
    required this.candidates,
    required this.scopes,
  });

  final List<ConnectionRuleCandidate> candidates;
  final List<ConnectionRuleScope> scopes;

  @override
  State<_ConnectionRuleSetupSheet> createState() =>
      _ConnectionRuleSetupSheetState();
}

class _ConnectionRuleSetupSheetState extends State<_ConnectionRuleSetupSheet> {
  late ConnectionRuleCandidate _selectedCandidate;
  late ConnectionRuleScope _selectedScope;
  bool _scopeManuallyChanged = false;

  @override
  void initState() {
    super.initState();
    _selectedCandidate = widget.candidates.first;
    _selectedScope = defaultRuleScopeForCandidate(
      candidate: _selectedCandidate,
      scopes: widget.scopes,
    );
  }

  String _candidateLabel(
    AppLocalizations l,
    ConnectionRuleCandidate candidate,
  ) {
    if (candidate.isProcessWide) {
      return '${candidate.action.value} (${l.entireProcess})';
    }
    return '${candidate.action.value} · ${candidate.content}';
  }

  String _scopeLabel(AppLocalizations l, ConnectionRuleScope scope) {
    return switch (scope) {
      ConnectionRuleScope.profile => l.currentProfileRules,
      ConnectionRuleScope.session => l.sessionRules,
      ConnectionRuleScope.global => l.globalRules,
    };
  }

  String _scopeNote(AppLocalizations l, ConnectionRuleScope scope) {
    return switch (scope) {
      ConnectionRuleScope.profile => l.ruleScopeProfileNote,
      ConnectionRuleScope.session => l.ruleScopeSessionNote,
      ConnectionRuleScope.global => l.ruleScopeGlobalNote,
    };
  }

  @override
  Widget build(BuildContext context) {
    final l = context.appLocalizations;
    return FormPage(
      title: l.createRuleSetupTitle,
      onSave: () => Navigator.of(
        context,
      ).pop((candidate: _selectedCandidate, scope: _selectedScope)),
      children: [
        generateSection(
          title: l.rulePreset,
          items: [
            ListItem<ConnectionRuleCandidate>.options(
              title: Text(l.ruleType),
              subtitle: Text(
                [
                  _selectedCandidate.content,
                  _selectedCandidate.isProcessWide
                      ? l.entireProcessNote
                      : l.ruleAffectsMatchingConnections,
                ].join('\n'),
              ),
              options: widget.candidates,
              value: _selectedCandidate,
              textBuilder: (candidate) => _candidateLabel(l, candidate),
              onChanged: (value) {
                setState(() {
                  _selectedCandidate = value;
                  if (!_scopeManuallyChanged) {
                    _selectedScope = defaultRuleScopeForCandidate(
                      candidate: value,
                      scopes: widget.scopes,
                    );
                  }
                });
              },
            ),
            if (widget.scopes.length > 1)
              ListItem<ConnectionRuleScope>.options(
                title: Text(l.ruleScope),
                subtitle: Text(_scopeNote(l, _selectedScope)),
                options: widget.scopes,
                value: _selectedScope,
                textBuilder: (scope) => _scopeLabel(l, scope),
                onChanged: (value) {
                  setState(() {
                    _selectedScope = value;
                    _scopeManuallyChanged = true;
                  });
                },
              ),
          ],
        ),
      ],
    );
  }
}

/// Removes the rule a connection matched, from the scope that owns it.
Future<void> deleteConnectionRule(
  BuildContext context,
  WidgetRef ref,
  MatchedLocalRule matchedLocalRule, {
  VoidCallback? onCloseConnection,
}) async {
  final l = context.appLocalizations;
  final rule = matchedLocalRule.rule;
  final confirmed = await dialogs.showMessage(
    title: l.deleteMatchedRule,
    message: TextSpan(text: l.deleteRuleMessage(rule.rawValue)),
    destructive: true,
    confirmText: l.delete,
  );
  if (confirmed != true || !context.mounted) {
    return;
  }
  final profile = ref.read(currentProfileProvider);
  if (matchedLocalRule.scope == ConnectionRuleScope.session) {
    ref.read(sessionRulesProvider.notifier).del(rule.id);
    if (ref.exists(setupActionProvider)) {
      ref
          .read(setupActionProvider.notifier)
          .applyProfileDebounce(silence: true);
    }
  } else if (matchedLocalRule.scope == ConnectionRuleScope.profile &&
      profile != null) {
    ref.read(profileRulesProvider(profile.id).notifier).delAll([rule.id]);
    if (profile.type == ProfileType.custom && ref.exists(setupActionProvider)) {
      ref
          .read(setupActionProvider.notifier)
          .applyProfileDebounce(silence: true);
    }
  } else {
    ref.read(globalRulesProvider.notifier).delAll([rule.id]);
  }
  dialogs.showBanner(
    onCloseConnection == null
        ? l.ruleDeleted(rule.rawValue)
        : l.ruleDeletedReconnecting(rule.rawValue),
  );
  onCloseConnection?.call();
}
