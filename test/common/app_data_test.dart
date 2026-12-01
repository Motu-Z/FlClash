import 'dart:io';

import 'package:drift/drift.dart';
import 'package:fl_clash/common/app_data.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/database/database.dart' as db;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart';

import '../helpers/app_paths.dart';
import '../helpers/preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory home;

  setUpAll(() async {
    home = Directory.systemTemp.createTempSync('flclash-app-data-');
    await useAppPaths(home);
  });

  tearDownAll(() {
    if (home.existsSync()) home.deleteSync(recursive: true);
  });

  test('clears what a startup failure left behind without the Core', () async {
    await mockPreferences();
    await preferences.setVersion(7);
    final databaseFile = File(await appPath.databasePath)
      ..writeAsStringSync('not a database');
    final profilesDir = Directory(join(await appPath.profilesPath, '1'))
      ..createSync(recursive: true);
    final broken = db.Database(
      LazyDatabase(() async => throw const FileSystemException('corrupt')),
    );
    final previous = db.database;
    db.database = broken;
    addTearDown(() => db.database = previous);
    await expectLater(broken.profilesDao.query().get(), throwsA(anything));

    await clearAppData();

    expect(await preferences.getVersion(), 0);
    expect(
      databaseFile.existsSync(),
      isFalse,
      reason:
          'a database that failed to open rethrows from close, and it is '
          'the file most likely to be why startup failed',
    );
    expect(profilesDir.parent.existsSync(), isFalse);
  });

  group('adopting the directory an earlier build wrote', () {
    late Directory root;

    setUp(() {
      root = Directory.systemTemp.createTempSync('flclash-legacy-');
    });

    tearDown(() {
      if (root.existsSync()) root.deleteSync(recursive: true);
    });

    String path(String name) => join(root.path, name);

    test('moves the legacy directory when the new one is absent', () async {
      final legacy = Directory(path(legacyDataDirectoryName))
        ..createSync(recursive: true);
      File(
        join(legacy.path, 'shared_preferences.json'),
      ).writeAsStringSync('{}');

      expect(
        await adoptLegacyDataDirectory(
          home: path('FlClash'),
          legacy: legacy.path,
        ),
        isTrue,
      );
      expect(
        File(join(path('FlClash'), 'shared_preferences.json')).existsSync(),
        isTrue,
        reason: 'an update must keep the profiles the old name held',
      );
      expect(legacy.existsSync(), isFalse);
    });

    test(
      'replaces a new directory the failed first launch left empty',
      () async {
        Directory(path('FlClash')).createSync(recursive: true);
        final legacy = Directory(path(legacyDataDirectoryName))
          ..createSync(recursive: true);
        File(join(legacy.path, 'database.sqlite')).writeAsStringSync('db');

        expect(
          await adoptLegacyDataDirectory(
            home: path('FlClash'),
            legacy: legacy.path,
          ),
          isTrue,
        );
        expect(
          File(join(path('FlClash'), 'database.sqlite')).existsSync(),
          isTrue,
        );
      },
    );

    test('leaves a new directory that already holds data alone', () async {
      final home = Directory(path('FlClash'))..createSync(recursive: true);
      File(join(home.path, 'database.sqlite')).writeAsStringSync('new');
      final legacy = Directory(path(legacyDataDirectoryName))
        ..createSync(recursive: true);
      File(join(legacy.path, 'database.sqlite')).writeAsStringSync('old');

      expect(
        await adoptLegacyDataDirectory(home: home.path, legacy: legacy.path),
        isFalse,
      );
      expect(
        File(join(home.path, 'database.sqlite')).readAsStringSync(),
        'new',
      );
    });

    test(
      'reports nothing to adopt when the legacy directory is gone',
      () async {
        expect(
          await adoptLegacyDataDirectory(
            home: path('FlClash'),
            legacy: path(legacyDataDirectoryName),
          ),
          isFalse,
        );
      },
    );
  });
}
