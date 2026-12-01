import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/database/database.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' show dirname, join;

/// The product name the fork's earlier Windows builds carried; the app data
/// directory is named after it.
const legacyDataDirectoryName = 'FlClash ZMotu';

/// Adopts the data directory an earlier build wrote under its old product name,
/// so an update keeps the profiles and settings of the install it replaces.
Future<void> migrateLegacyDataDirectory() async {
  if (!system.isWindows) {
    return;
  }
  final home = await appPath.homeDirPath;
  await adoptLegacyDataDirectory(
    home: home,
    legacy: join(dirname(home), legacyDataDirectoryName),
  );
}

/// True once the legacy directory took the place of an absent or empty one.
@visibleForTesting
Future<bool> adoptLegacyDataDirectory({
  required String home,
  required String legacy,
}) async {
  try {
    final legacyDirectory = Directory(legacy);
    if (!await legacyDirectory.exists()) {
      return false;
    }
    final homeDirectory = Directory(home);
    if (await homeDirectory.exists()) {
      final empty = await homeDirectory.list().isEmpty;
      if (!empty) {
        return false;
      }
      await homeDirectory.delete();
    }
    await legacyDirectory.rename(home);
    return true;
  } catch (error) {
    commonPrint.log(
      'adopting $legacy failed: $error',
      logLevel: LogLevel.warning,
    );
    return false;
  }
}

Future<void> clearAppData() async {
  await preferences.clearPreferences();
  try {
    await database.close();
  } catch (error) {
    // Drift rethrows a failed open from close; that file still has to go.
    commonPrint.log(
      'close database failed: $error',
      logLevel: LogLevel.warning,
    );
  }
  final databasePath = await appPath.databasePath;
  await File(databasePath).safeDelete(recursive: true);
  await File('$databasePath-wal').safeDelete(recursive: true);
  await File('$databasePath-shm').safeDelete(recursive: true);
  await Directory(await appPath.profilesPath).safeDelete(recursive: true);
}
