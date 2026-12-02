import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'tracker_mitm_host.dart';
import 'tracker_rule_helper.dart';
import 'tracker_texts.dart';

/// What a page lets a connection's menu do to its list.
class TrackerMenuActions {
  final ValueChanged<TrackerInfo>? close;
  final ValueChanged<TrackerInfo>? onlyApp;
  final ValueChanged<TrackerInfo>? hideHost;

  const TrackerMenuActions({this.close, this.onlyApp, this.hideHost});
}

class TrackerMenuScope extends InheritedWidget {
  final TrackerMenuActions actions;

  const TrackerMenuScope({
    super.key,
    required this.actions,
    required super.child,
  });

  static TrackerMenuActions? of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<TrackerMenuScope>()?.actions;

  @override
  bool updateShouldNotify(TrackerMenuScope oldWidget) => false;
}

void watchConnectionRuleSources(WidgetRef ref) {
  final profile = ref.watch(currentProfileProvider);
  if (profile != null) {
    ref.watch(profileRulesProvider(profile.id));
  }
  ref.watch(globalRulesProvider);
  ref.watch(sessionRulesProvider);
}

/// What the ⋯ at the head of a connection's detail offers.
List<PopupMenuItem> trackerDetailMenuItems(
  BuildContext context,
  WidgetRef ref,
  TrackerInfo trackerInfo,
) {
  final appLocalizations = context.appLocalizations;
  final metadata = trackerInfo.metadata;
  final destination = trackerEndpointText(
    metadata.destinationIP,
    metadata.destinationPort,
  );
  final mitmChange = mitmHostChangeOf(
    appLocalizations,
    metadata,
    ref.read(patchClashConfigProvider).mitm,
  );
  final profile = ref.read(currentProfileProvider);
  final profileRules = profile == null
      ? const <Rule>[]
      : ref.read(profileRulesProvider(profile.id)).value ?? const <Rule>[];
  final disabledGlobalRuleIds = profile == null
      ? const <int>{}
      : (ref.read(profileDisabledRuleIdsProvider(profile.id)).value ??
                const <int>[])
            .toSet();
  final globalRules = [
    for (final rule in ref.read(globalRulesProvider).value ?? const <Rule>[])
      if (!disabledGlobalRuleIds.contains(rule.id)) rule,
  ];
  final matchedLocal = findMatchedLocalRule(
    trackerInfo: trackerInfo,
    profileRules: profileRules,
    globalRules: globalRules,
    sessionRules: ref.read(sessionRulesProvider.notifier).rulesOf(profile?.id),
    supportsGlobalRules: true,
  );
  final close = TrackerMenuScope.of(context)?.close;
  final onClose = close == null ? null : () => close(trackerInfo);
  final createLabel = matchedLocal == null && trackerInfo.rule.isNotEmpty
      ? appLocalizations.createOverrideRule
      : appLocalizations.createRuleFromConnection;

  return [
    if (metadata.host.isNotEmpty)
      copyMenuItem(appLocalizations.copyHost, metadata.host),
    if (destination.isNotEmpty)
      copyMenuItem(appLocalizations.copyDestination, destination),
    copyMenuItem(
      appLocalizations.copySummary,
      trackerSummaryText(appLocalizations, trackerInfo),
    ),
    if (matchedLocal != null) ...[
      PopupMenuItem(
        glyph: AppGlyphs.edit,
        label: appLocalizations.editMatchedRule,
        section: const PopupMenuSection(),
        onPressed: () => unawaited(
          openConnectionRuleFlow(
            context,
            ref,
            trackerInfo,
            matchedLocalRule: matchedLocal,
            onCloseConnection: onClose,
          ),
        ),
      ),
      PopupMenuItem(
        glyph: AppGlyphs.delete,
        label: appLocalizations.deleteMatchedRule,
        onPressed: () => unawaited(
          deleteConnectionRule(
            context,
            ref,
            matchedLocal,
            onCloseConnection: trackerInfo.isActive ? onClose : null,
          ),
        ),
      ),
    ],
    PopupMenuItem(
      glyph: AppGlyphs.addCircle,
      label: createLabel,
      section: matchedLocal == null ? const PopupMenuSection() : null,
      onPressed: () => unawaited(
        openConnectionRuleFlow(
          context,
          ref,
          trackerInfo,
          onCloseConnection: onClose,
        ),
      ),
    ),
    if (rsFeature && mitmChange != null)
      PopupMenuItem(
        glyph: AppGlyphs.lock,
        label: mitmChange.title,
        section: const PopupMenuSection(),
        onPressed: () => applyMitmHostChange(ref, mitmChange),
      ),
  ];
}
