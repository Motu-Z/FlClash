import 'package:fl_clash/common/constant.dart';
import 'package:fl_clash/common/release_version.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import 'web_page.dart';

@visibleForTesting
Future<bool> Function(Uri uri) launchReleasePage = openWebPage;

const _builtReleaseTag = String.fromEnvironment('RELEASE_TAG');

/// A prerelease build carries only `X.Y.Z` as its version name, so the tag
/// tool/package.dart writes into env.json is what tells it apart.
ReleaseVersion installedReleaseVersion(
  String packageVersion, {
  String builtTag = _builtReleaseTag,
}) {
  return ReleaseVersion.tryParse(builtTag) ??
      ReleaseVersion.tryParse(packageVersion) ??
      const ReleaseVersion(0, 0, 0);
}

/// About names a prerelease by its tag, which its version name leaves out.
String installedVersionLabel(
  String packageVersion, {
  String builtTag = _builtReleaseTag,
}) => ReleaseVersion.tryParse(builtTag)?.toString() ?? 'v$packageVersion';

/// A build tagged `vX.Y.Z-M.N` (or legacy `vX.Y.Z-ZMotu.N`) already carries
/// the fork revision, so only untagged (local or upstream) builds get one
/// appended.
String zmotuVersionLabel(String baseVersionLabel) {
  final base = baseVersionLabel.split('+').first;
  if (_zmotuSuffix.hasMatch(base)) {
    return base;
  }
  return '$base-M.$zmotuRevision';
}

final _zmotuSuffix = RegExp(r'-(?:M|ZMotu)\.[0-9]+$', caseSensitive: false);

/// Formats [versionLabel] for display on the About page, e.g.
/// `v0.9.5-M.3` -> `0.9.5 · M.3`.
String aboutVersionLabel(String versionLabel) {
  final stripped = versionLabel.replaceFirst(RegExp('^v'), '');
  final match = _zmotuSuffix.firstMatch(stripped);
  if (match == null) {
    return stripped;
  }
  final prefix = stripped.substring(0, match.start);
  final suffix = stripped.substring(match.start + 1);
  return '$prefix · $suffix';
}

/// The installed version as the update card sets it beside a tag without its
/// leading `v`.
String installedVersionName(
  String packageVersion, {
  String builtTag = _builtReleaseTag,
}) => installedVersionLabel(
  packageVersion,
  builtTag: builtTag,
).replaceFirst(RegExp('^v'), '');

Future<bool> openReleasePage(String tag) {
  return launchReleasePage(
    Uri.https('github.com', '/$repository/releases/tag/$tag'),
  );
}
