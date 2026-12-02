import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'tracker_menu.dart';
import 'tracker_rule_helper.dart';

/// The local rule this connection falls under, if it falls under one.
///
/// A rule is a condition rather than one connection, so this reads it back
/// from the rule lists on every rebuild: an edit or a deletion on one
/// connection shows up here, and here it can be changed or removed without
/// leaving the connection that raised the question.
class TrackerLocalRuleSection extends ConsumerWidget {
  final TrackerInfo trackerInfo;
  final bool atTop;

  const TrackerLocalRuleSection({
    super.key,
    required this.trackerInfo,
    this.atTop = false,
  });

  void _setEnabled(
    WidgetRef ref, {
    required int profileId,
    required int ruleId,
    required bool enabled,
  }) {
    final notifier = ref.read(
      profileDisabledRuleIdsProvider(profileId).notifier,
    );
    if (enabled) {
      notifier.del(ruleId);
    } else {
      notifier.put(ruleId);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final appLocalizations = context.appLocalizations;
    final profileId = ref.watch(currentProfileIdProvider);
    if (profileId == null) {
      return const SizedBox.shrink();
    }
    final profileRules = ref.watch(profileRulesProvider(profileId)).value;
    final globalRules = ref.watch(globalRulesProvider).value;
    if (profileRules == null || globalRules == null) {
      return const SizedBox.shrink();
    }
    final disabledRuleIds =
        (ref.watch(profileDisabledRuleIdsProvider(profileId)).value ??
                const <int>[])
            .toSet();
    final sessionRules = ref
        .watch(sessionRulesProvider)
        .where((item) => item.profileId == profileId)
        .map((item) => item.rule)
        .toList();
    final matchedLocalRule = findMatchedLocalRule(
      trackerInfo: trackerInfo,
      profileRules: profileRules,
      globalRules: [
        for (final rule in globalRules)
          if (!disabledRuleIds.contains(rule.id)) rule,
      ],
      sessionRules: sessionRules,
    );
    if (matchedLocalRule == null) {
      return const SizedBox.shrink();
    }
    final rule = matchedLocalRule.rule;
    final isGlobal = matchedLocalRule.scope == ConnectionRuleScope.global;
    final scopeLabel = switch (matchedLocalRule.scope) {
      ConnectionRuleScope.profile => appLocalizations.currentProfileRules,
      ConnectionRuleScope.session => appLocalizations.sessionRules,
      ConnectionRuleScope.global => appLocalizations.globalRules,
    };
    final close = TrackerMenuScope.of(context)?.close;
    return generateSection(
      atTop: atTop,
      title: appLocalizations.localRule,
      items: [
        ListItem(
          title: Text(
            rule.rawValue,
            style: AppTextStyle.subheadline.of(context).toJetBrainsMono,
          ),
          subtitle: Text(scopeLabel),
          trailing: isGlobal
              ? Switch(
                  value: !disabledRuleIds.contains(rule.id),
                  onChanged: (value) => _setEnabled(
                    ref,
                    profileId: profileId,
                    ruleId: rule.id,
                    enabled: value,
                  ),
                )
              : null,
        ),
        ListItem(
          leading: const GlyphIcon(AppGlyphs.edit),
          title: Text(appLocalizations.editMatchedRule),
          onTap: () => openConnectionRuleFlow(
            context,
            ref,
            trackerInfo,
            matchedLocalRule: matchedLocalRule,
            onCloseConnection: close == null ? null : () => close(trackerInfo),
          ),
        ),
        ListItem(
          leading: const GlyphIcon(AppGlyphs.delete),
          title: Text(appLocalizations.deleteMatchedRule),
          onTap: () => deleteConnectionRule(
            context,
            ref,
            matchedLocalRule,
            onCloseConnection: trackerInfo.isActive && close != null
                ? () => close(trackerInfo)
                : null,
          ),
        ),
      ],
    );
  }
}
