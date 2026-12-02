import 'dart:async';
import 'dart:io';

import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/views/app_proxy/app_proxy_models.dart';
import 'package:fl_clash/views/app_proxy/app_proxy_provider.dart';
import 'package:fl_clash/l10n/l10n.dart';
import 'package:fl_clash/views/config/network.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_api/rust_api.dart' show RunningProcessInfo;
import 'package:yaml/yaml.dart';

import '../helpers/app_paths.dart';
import '../helpers/preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AppProxy auto-refresh concurrency and error retention', () {
    const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('zmotu_features_test_');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (_) async => tempDir.path);
      await useAppPaths(tempDir);
      await mockPreferences({});
      AppProxyNotifier.readManualPaths = preferences.getWindowsAppProxyPaths;
      AppProxyNotifier.writeManualPaths = preferences.saveWindowsAppProxyPaths;
      AppProxyNotifier.checkPathExists = (_) async => true;
    });

    tearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, null);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test(
      'skips overlapping background refresh and keeps valid list on failure',
      () async {
        final firstCompleter = Completer<List<RunningProcessInfo>>();
        var fetchCount = 0;
        AppProxyNotifier.processFetcher = () {
          fetchCount++;
          if (fetchCount == 1) {
            return firstCompleter.future;
          }
          throw StateError('enumerator temporary failure');
        };

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final notifier = container.read(appProxyProvider.notifier);
        notifier.setSearchQuery('chrome');
        notifier.setFilter(AppProxyFilter.running);

        final firstRefresh = notifier.refreshProcesses();
        final overlappedBackground = notifier.refreshProcesses(
          background: true,
        );
        await overlappedBackground;
        expect(fetchCount, 1);

        firstCompleter.complete(const [
          RunningProcessInfo(
            pid: 1234,
            name: 'chrome.exe',
            executablePath: r'C:\Program Files\Google\Chrome\chrome.exe',
          ),
        ]);
        await firstRefresh;

        expect(
          container.read(appProxyProvider).runningProcesses.value?.length,
          1,
        );
        expect(container.read(appProxyProvider).lastRefreshFailed, isFalse);

        await notifier.refreshProcesses(background: true);
        final afterFail = container.read(appProxyProvider);
        expect(afterFail.lastRefreshFailed, isTrue);
        expect(afterFail.runningProcesses.value?.length, 1);
        expect(afterFail.searchQuery, 'chrome');
        expect(afterFail.filter, AppProxyFilter.running);
      },
    );
  });

  group('Windows TUN virtual adapter name validation and config output', () {
    test('validates empty, length limit, and Windows invalid characters', () {
      final zh = lookupAppLocalizations(const Locale('zh'));
      final en = lookupAppLocalizations(const Locale('en'));
      expect(validateWindowsTunDeviceName('', zh), zh.tunDeviceNameEmpty);
      expect(validateWindowsTunDeviceName('   ', en), en.tunDeviceNameEmpty);
      expect(
        validateWindowsTunDeviceName(
          'A' * (maxWindowsTunDeviceNameLength + 1),
          zh,
        ),
        zh.tunDeviceNameTooLong(maxWindowsTunDeviceNameLength),
      );
      for (final bad in [
        r'a\b',
        'a/b',
        'a:b',
        'a*b',
        'a?b',
        'a"b',
        'a<b',
        'a>b',
        'a|b',
      ]) {
        expect(
          validateWindowsTunDeviceName(bad, en),
          en.tunDeviceNameInvalidChars,
          reason: 'Expected $bad to be rejected',
        );
      }
      expect(validateWindowsTunDeviceName('FlClash-ZMotu', zh), isNull);
      expect(validateWindowsTunDeviceName('工作网卡', zh), isNull);
    });

    test('writes custom tun.device into generated profile config', () async {
      final result = await makeRealProfileTask(
        const MakeRealProfileState(
          profilesPath: '/profiles',
          profileId: 1,
          profileType: ProfileType.url,
          rawConfig: <String, dynamic>{'rules': <String>[]},
          realPatchConfig: PatchClashConfig(
            tun: Tun(enable: true, device: 'ZMotuTun'),
          ),
          appendSystemDns: false,
          proxyGroups: [],
          rules: [],
          addedRules: [],
          defaultUA: 'FlClash-Test',
        ),
      );
      final config = loadYaml(result.yaml) as YamlMap;
      final tun = config['tun'] as YamlMap;
      expect(tun['enable'], isTrue);
      expect(tun['device'], 'ZMotuTun');
    });
  });

  group('ZMotu version label formatting', () {
    test('appends -M revision without altering base version semantics', () {
      expect(
        zmotuVersionLabel(installedVersionLabel('0.9.5+2026110401')),
        'v0.9.5-M.$zmotuRevision',
      );
      expect(
        zmotuVersionLabel(installedVersionLabel('0.10.0+2027010101')),
        'v0.10.0-M.$zmotuRevision',
      );
      expect(
        zmotuVersionLabel(
          installedVersionLabel('1.2.0', builtTag: 'v1.2.0-pre.3+1'),
        ),
        'v1.2.0-pre.3-M.$zmotuRevision',
      );
    });

    test('keeps existing -M.N and legacy -ZMotu.N fork tags intact', () {
      expect(
        zmotuVersionLabel(
          installedVersionLabel('0.9.5+2026110401', builtTag: 'v0.9.5-M.2'),
        ),
        'v0.9.5-M.2',
      );
      expect(
        zmotuVersionLabel(
          installedVersionLabel('0.9.5+2026110401', builtTag: 'v0.9.5-ZMotu.2'),
        ),
        'v0.9.5-ZMotu.2',
      );
      expect(zmotuVersionLabel('v0.9.5-M.7'), 'v0.9.5-M.7');
      expect(zmotuVersionLabel('v0.9.5-ZMotu.7'), 'v0.9.5-ZMotu.7');
    });

    test('formats About version label cleanly', () {
      expect(aboutVersionLabel('v0.9.5-M.3'), '0.9.5 · M.3');
      expect(aboutVersionLabel('v0.9.5-ZMotu.3'), '0.9.5 · ZMotu.3');
      expect(aboutVersionLabel('v0.9.5'), '0.9.5');
    });
  });
}
