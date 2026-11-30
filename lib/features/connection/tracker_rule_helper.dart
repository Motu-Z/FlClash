import 'dart:async';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/features/form/form.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/views/app_proxy/app_proxy_models.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

enum ConnectionRuleScope { profile, global }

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

MatchedLocalRule? findMatchedLocalRule({
  required TrackerInfo trackerInfo,
  required List<Rule> profileRules,
  required List<Rule> globalRules,
  bool supportsGlobalRules = true,
}) {
  final action = _ruleActionFromTrackerName(trackerInfo.rule);
  final payload = trackerInfo.rulePayload.trim();
  if (action == null || payload.isEmpty) {
    return null;
  }
  final targetKey = normalizeRuleMatchContent(action, payload);
  for (final rule in profileRules) {
    if (rule.ruleAction == action &&
        normalizeRuleMatchContent(action, rule.content ?? '') == targetKey) {
      return MatchedLocalRule(rule: rule, scope: ConnectionRuleScope.profile);
    }
  }
  if (supportsGlobalRules) {
    for (final rule in globalRules) {
      if (rule.ruleAction == action &&
          normalizeRuleMatchContent(action, rule.content ?? '') == targetKey) {
        return MatchedLocalRule(rule: rule, scope: ConnectionRuleScope.global);
      }
    }
  }
  return null;
}

List<ConnectionRuleScope> availableRuleScopes(Profile? profile) {
  if (profile == null) {
    return const [ConnectionRuleScope.global];
  }
  return const [ConnectionRuleScope.profile, ConnectionRuleScope.global];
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
  bool supportsGlobalRules = true,
  required Metadata metadata,
  required bool isZh,
  int? editingRuleId,
}) {
  final key = normalizeRuleMatchContent(
    candidate.ruleAction,
    candidate.content ?? '',
  );
  final target = (candidate.ruleTarget ?? '').trim();
  final targetScopeRules = targetScope == ConnectionRuleScope.profile
      ? profileRules
      : globalRules;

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
        final scopeLabel = isZh ? '当前配置规则' : 'current profile rules';
        warnings.add(
          isZh
              ? '$scopeLabel中已存在同条件规则 (${rule.rawValue})，且优先级高于全局规则，新规则将被遮蔽。'
              : 'A matching rule (${rule.rawValue}) already exists in $scopeLabel and takes precedence over global rules.',
        );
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
        warnings.add(
          isZh
              ? '全局规则中存在同条件但不同目标的规则 (${rule.rawValue})，当前配置规则会优先生效并覆盖全局规则。'
              : 'Global rules contain the same condition with a different target (${rule.rawValue}); the profile rule will take precedence.',
        );
        break;
      }
    }
  }

  final processPath = metadata.processPath.trim();
  final normalizedProcess = processPath.isEmpty
      ? ''
      : normalizeWindowsExecutablePath(processPath);
  final combinedRules = [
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
      if (inProfile || targetScope == ConnectionRuleScope.global) {
        warnings.add(
          isZh
              ? '已存在同进程的 PROCESS-PATH 规则 (${shadowingProcessRule.rawValue}) 且优先级更高/同级前置，当前域名或 IP 规则可能被该进程规则遮蔽。'
              : 'An existing PROCESS-PATH rule (${shadowingProcessRule.rawValue}) may shadow this domain/IP rule for that process.',
        );
      }
    }
  }

  if (candidate.ruleAction == RuleAction.PROCESS_PATH) {
    warnings.add(
      isZh
          ? 'PROCESS-PATH 规则作用于整个进程，且优先级高于订阅域名规则，会影响该进程访问的所有网站。'
          : 'PROCESS-PATH applies to the entire process ahead of domain rules and affects all hosts it visits.',
    );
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
  final isZh = Localizations.localeOf(context).languageCode == 'zh';
  final profile = ref.read(currentProfileProvider);
  final scopes = availableRuleScopes(profile);
  const supportsGlobal = true;
  final profileRules = profile == null
      ? const <Rule>[]
      : await ref.read(profileRulesProvider(profile.id).future);
  final globalRules = await ref.read(globalRulesProvider.future);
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
      dialogs.showBanner(
        isZh
            ? '当前连接缺少可用的域名、目标 IP 或进程路径，无法生成规则'
            : 'Cannot build a rule: connection lacks host, destination IP, and process path.',
        level: BannerLevel.warning,
      );
      return;
    }
    final picked = await _pickCandidateAndScope(
      context,
      candidates: candidates,
      scopes: scopes,
      isZh: isZh,
    );
    if (picked == null || !context.mounted) {
      return;
    }
    initialRule = picked.candidate.toPrefilledRule();
    targetScope = picked.scope;
  }

  final exits = customExitsOf([
    ...profileRules,
    ...globalRules,
    if (initialRule.customExit) initialRule,
  ]);

  final edited = await showFormSheet<Rule>(
    context: context,
    builder: (_) => RuleForm(rule: initialRule, exits: exits),
  );
  if (edited == null || !context.mounted) {
    return;
  }

  final report = evaluateRuleConflicts(
    candidate: edited,
    targetScope: targetScope,
    profileRules: profileRules,
    globalRules: globalRules,
    supportsGlobalRules: supportsGlobal,
    metadata: trackerInfo.metadata,
    isZh: isZh,
    editingRuleId: editingId,
  );

  if (report.isExactDuplicate) {
    dialogs.showBanner(
      isZh
          ? '目标作用域中已存在完全相同的规则：${edited.rawValue}'
          : 'Identical rule already exists in target scope: ${edited.rawValue}',
      level: BannerLevel.info,
    );
    return;
  }

  var ruleToSave = edited;
  if (report.sameConditionRule != null) {
    final existing = report.sameConditionRule!;
    final confirmOverwrite = await dialogs.showMessage(
      title: isZh ? '发现同条件规则' : 'Matching Condition Exists',
      message: TextSpan(
        text: isZh
            ? '当前作用域已存在同条件规则：\n${existing.rawValue}\n\n是否将其目标更新为 ${edited.ruleTarget}？'
            : 'A rule with the same condition already exists:\n${existing.rawValue}\n\nUpdate its target to ${edited.ruleTarget}?',
      ),
      confirmText: isZh ? '覆盖更新' : 'Overwrite',
    );
    if (confirmOverwrite != true || !context.mounted) {
      return;
    }
    ruleToSave = edited.copyWith(id: existing.id, order: existing.order);
  }

  if (report.warnings.isNotEmpty) {
    final proceed = await dialogs.showMessage(
      title: isZh ? '规则优先级提示' : 'Rule Precedence Warning',
      message: TextSpan(text: report.warnings.join('\n\n')),
      confirmText: isZh ? '继续保存' : 'Save Anyway',
    );
    if (proceed != true || !context.mounted) {
      return;
    }
  }

  if (targetScope == ConnectionRuleScope.profile && profile != null) {
    ref.read(profileRulesProvider(profile.id).notifier).put(ruleToSave);
    if (profile.type == ProfileType.custom && ref.exists(setupActionProvider)) {
      ref
          .read(setupActionProvider.notifier)
          .applyProfileDebounce(silence: true);
    }
  } else {
    ref.read(globalRulesProvider.notifier).put(ruleToSave);
  }

  final scopeName = targetScope == ConnectionRuleScope.profile
      ? (isZh ? '当前配置规则' : 'Current profile rules')
      : (isZh ? '全局规则' : 'Global rules');

  dialogs.showBanner(
    isZh
        ? '已写入$scopeName：${ruleToSave.rawValue}。已建立的旧连接不会自动重匹配新规则。'
        : 'Saved to $scopeName: ${ruleToSave.rawValue}. Existing connections will not re-match automatically.',
    level: BannerLevel.info,
  );

  if (trackerInfo.isActive && onCloseConnection != null && context.mounted) {
    final closeNow = await dialogs.showMessage(
      title: isZh ? '使新规则立即生效？' : 'Apply to Active Connection?',
      message: TextSpan(
        text: isZh
            ? '当前连接仍处于活动状态，是否仅关闭此连接以便客户端重建连接并命中新规则？'
            : 'This connection is still active. Close only this connection so the app reconnects using the new rule?',
      ),
      confirmText: isZh ? '关闭此连接' : 'Close Connection',
    );
    if (closeNow == true) {
      onCloseConnection();
    }
  }
}

Future<({ConnectionRuleCandidate candidate, ConnectionRuleScope scope})?>
_pickCandidateAndScope(
  BuildContext context, {
  required List<ConnectionRuleCandidate> candidates,
  required List<ConnectionRuleScope> scopes,
  required bool isZh,
}) {
  return showSheet<
    ({ConnectionRuleCandidate candidate, ConnectionRuleScope scope})
  >(
    context: context,
    builder: (sheetContext) => _ConnectionRuleSetupSheet(
      candidates: candidates,
      scopes: scopes,
      isZh: isZh,
    ),
  );
}

class _ConnectionRuleSetupSheet extends StatefulWidget {
  const _ConnectionRuleSetupSheet({
    required this.candidates,
    required this.scopes,
    required this.isZh,
  });

  final List<ConnectionRuleCandidate> candidates;
  final List<ConnectionRuleScope> scopes;
  final bool isZh;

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

  String _candidateLabel(ConnectionRuleCandidate candidate) {
    if (candidate.isProcessWide) {
      return widget.isZh
          ? '${candidate.action.value}（整个进程）'
          : '${candidate.action.value} (entire process)';
    }
    return '${candidate.action.value} · ${candidate.content}';
  }

  String _scopeLabel(ConnectionRuleScope scope) {
    return scope == ConnectionRuleScope.profile
        ? (widget.isZh ? '当前配置规则' : 'Current profile rules')
        : (widget.isZh ? '全局规则' : 'Global rules');
  }

  @override
  Widget build(BuildContext context) {
    return FormPage(
      title: widget.isZh ? '从连接创建规则' : 'Create Rule from Connection',
      onSave: () => Navigator.of(
        context,
      ).pop((candidate: _selectedCandidate, scope: _selectedScope)),
      children: [
        generateSection(
          title: widget.isZh ? '规则预设' : 'Rule Preset',
          items: [
            ListItem<ConnectionRuleCandidate>.options(
              title: Text(widget.isZh ? '规则类型' : 'Rule Type'),
              subtitle: Text(
                _selectedCandidate.isProcessWide
                    ? '${_selectedCandidate.content}\n${widget.isZh ? '注意：将影响整个进程的所有连接' : 'Note: affects the entire process'}'
                    : _selectedCandidate.content,
              ),
              options: widget.candidates,
              value: _selectedCandidate,
              textBuilder: _candidateLabel,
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
                title: Text(widget.isZh ? '规则作用域' : 'Rule Scope'),
                subtitle: Text(
                  _selectedScope == ConnectionRuleScope.profile
                      ? (widget.isZh
                            ? '仅对当前配置生效，优先级高于全局规则'
                            : 'Applies to this profile only; takes precedence over global rules')
                      : (widget.isZh
                            ? '对所有配置生效（含自定义配置）'
                            : 'Applies to all profiles (including custom)'),
                ),
                options: widget.scopes,
                value: _selectedScope,
                textBuilder: _scopeLabel,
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
