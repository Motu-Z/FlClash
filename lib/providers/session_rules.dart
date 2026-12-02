import 'package:fl_clash/models/models.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// A rule that lives only as long as the app runs.
///
/// The core has no per-connection routing: a rule is a condition, matched when
/// a connection is made. A one-off correction is therefore a rule that must
/// outlive the connection it was written from (writing it closes that
/// connection so it re-matches), but need not survive a restart. Keeping it
/// here rather than in the database is what makes it one-off: nothing is
/// written to disk, and nothing has to be cleaned up afterwards.
class SessionRule {
  const SessionRule({required this.profileId, required this.rule});

  /// The profile the rule was written under. A session rule overrides only
  /// that profile's rules, as a profile rule does.
  final int? profileId;
  final Rule rule;
}

class SessionRules extends Notifier<List<SessionRule>> {
  @override
  List<SessionRule> build() => const [];

  List<Rule> rulesOf(int? profileId) => [
    for (final item in state)
      if (item.profileId == profileId) item.rule,
  ];

  void put(SessionRule item) {
    state = [
      for (final current in state)
        if (current.rule.id != item.rule.id) current,
      item,
    ];
  }

  void del(int ruleId) {
    state = [
      for (final item in state)
        if (item.rule.id != ruleId) item,
    ];
  }
}

final sessionRulesProvider = NotifierProvider<SessionRules, List<SessionRule>>(
  SessionRules.new,
);
