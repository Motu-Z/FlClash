import 'dart:io';

import 'package:fl_clash/common/release_version.dart';

import 'models.dart';

final _tagPattern = RegExp(
  r'^v(\d+)\.(\d+)\.(\d+)(?:-(?:pre|(M|ZMotu))\.(\d+))?$',
);

const _fieldSeparator = '\u001f';
const _recordSeparator = '\u001e';

/// A release tag that matches `vMAJOR.MINOR.PATCH[-pre.N|-M.N|-ZMotu.N]`.
///
/// Every other tag in the repository is ignored on purpose: `backup-pre-squash-*`
/// and similar bookkeeping tags would otherwise show up in the generated
/// changelog as fake version sections.
class VersionTag implements Comparable<VersionTag> {
  const VersionTag({
    required this.name,
    required this.major,
    required this.minor,
    required this.patch,
    this.pre,
    this.fork,
    this.forkRevision,
  });

  final String name;
  final int major;
  final int minor;
  final int patch;
  final int? pre;
  final String? fork;
  final int? forkRevision;

  bool get isPrerelease => pre != null || fork != null;

  bool get isForkRelease => fork != null;

  String get version => '$major.$minor.$patch';

  String get upstreamTag => 'v$major.$minor.$patch';

  int get _tier {
    if (pre != null) {
      return 0;
    }
    if (fork != null) {
      return 1;
    }
    return 2;
  }

  static VersionTag? tryParse(String name) {
    final match = _tagPattern.firstMatch(name.trim());
    if (match == null) {
      return null;
    }
    final fork = match.group(4);
    final revision = match.group(5) == null ? null : int.parse(match.group(5)!);
    return VersionTag(
      name: name.trim(),
      major: int.parse(match.group(1)!),
      minor: int.parse(match.group(2)!),
      patch: int.parse(match.group(3)!),
      pre: fork == null ? revision : null,
      fork: fork,
      forkRevision: fork != null ? revision : null,
    );
  }

  @override
  int compareTo(VersionTag other) {
    final byMajor = major.compareTo(other.major);
    if (byMajor != 0) {
      return byMajor;
    }
    final byMinor = minor.compareTo(other.minor);
    if (byMinor != 0) {
      return byMinor;
    }
    final byPatch = patch.compareTo(other.patch);
    if (byPatch != 0) {
      return byPatch;
    }
    final byTier = _tier.compareTo(other._tier);
    if (byTier != 0) {
      return byTier;
    }
    if (pre != null && other.pre != null) {
      return pre!.compareTo(other.pre!);
    }
    if (forkRevision != null && other.forkRevision != null) {
      return forkRevision!.compareTo(other.forkRevision!);
    }
    return 0;
  }

  @override
  String toString() => name;
}

class GitException implements Exception {
  GitException(this.message);

  final String message;

  @override
  String toString() => message;
}

class Git {
  Git({this.workingDirectory});

  final String? workingDirectory;

  List<VersionTag> versionTags({String revision = 'HEAD'}) {
    final output = _run(['tag', '--merged', revision]);
    final tags = output
        .split('\n')
        .map(VersionTag.tryParse)
        .whereType<VersionTag>()
        .toList();
    tags.sort((a, b) => b.compareTo(a));
    return tags;
  }

  /// The `vX.Y.Z` tags, newest first; `backup-pre-squash-*` and other
  /// bookkeeping tags are no versions.
  List<ReleaseVersion> stableTags({String revision = 'HEAD'}) => [
    for (final tag in _run(['tag', '--merged', revision]).split('\n'))
      if (tag.startsWith('v'))
        if (ReleaseVersion.tryParse(tag) case final version?
            when version.isPublished && !version.isPrerelease)
          version,
  ]..sort((a, b) => b.compareTo(a));

  List<VersionTag> forkTags({String revision = 'HEAD'}) => versionTags(
    revision: revision,
  ).where((tag) => tag.isForkRelease).toList();

  String? mergeBase(String a, String b) => mergeBaseWith(a, [b]);

  String? mergeBaseWith(String a, List<String> refs) {
    for (final ref in refs) {
      final result = Process.runSync('git', [
        'merge-base',
        a,
        ref,
      ], workingDirectory: workingDirectory);
      if (result.exitCode != 0) {
        continue;
      }
      final value = (result.stdout as String).trim();
      if (value.isNotEmpty) {
        return value;
      }
    }
    return null;
  }

  bool tagExists(String name) =>
      _run(['tag', '--list', name]).trim().isNotEmpty;

  /// Whether this branch holds [name]; [tagExists] is also true of a tag on
  /// another one, from which no version is derived here.
  bool tagIsReachable(String name, {String revision = 'HEAD'}) =>
      _run(['tag', '--merged', revision, '--list', name]).trim().isNotEmpty;

  String tagDate(String name) =>
      _run(['log', '-1', '--format=%cs', name]).trim();

  String head() => _run(['rev-parse', 'HEAD']).trim();

  List<RawCommit> commits({String? from, required String to}) {
    final range = from == null ? to : '$from..$to';
    final output = _run([
      'log',
      '--no-merges',
      '--format=%H$_fieldSeparator%s$_fieldSeparator%b$_recordSeparator',
      range,
    ]);
    return output
        .split(_recordSeparator)
        .map((record) => record.trim())
        .where((record) => record.isNotEmpty)
        .map((record) {
          final fields = record.split(_fieldSeparator);
          return RawCommit(
            hash: fields[0].trim(),
            subject: fields.length > 1 ? fields[1] : '',
            body: fields.length > 2 ? fields[2] : '',
          );
        })
        .toList();
  }

  String _run(List<String> arguments) {
    final result = Process.runSync(
      'git',
      arguments,
      workingDirectory: workingDirectory,
    );
    if (result.exitCode != 0) {
      throw GitException('git ${arguments.join(' ')} failed: ${result.stderr}');
    }
    return result.stdout as String;
  }
}
