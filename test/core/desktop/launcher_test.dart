import 'dart:async';
import 'dart:io';

import 'package:fl_clash/core/desktop/launcher.dart';
import 'package:fl_clash/core/desktop/model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('createCoreSessionId returns lowercase 128-bit hex', () {
    expect(createCoreSessionId(), matches(RegExp(r'^[0-9a-f]{32}$')));
  });

  test('direct lease confirms an exit that happened before the stop', () async {
    final process = _FakeProcess(pid: 42, exitCode: Future.value(0));
    String? executable;
    List<String>? arguments;
    final launcher = DirectCoreLauncher(
      startProcess: (value, valueArguments) async {
        executable = value;
        arguments = valueArguments;
        return process;
      },
      corePath: 'FlClashCore',
    );

    final lease = await launcher.start(
      sessionId: '0123456789abcdef0123456789abcdef',
      address: 'test-address',
    );
    final result = await lease.stop(const Duration(seconds: 1));

    expect(lease.owner, CoreProcessOwner.direct);
    expect(lease.pid, 42);
    expect(executable, 'FlClashCore');
    expect(arguments, ['test-address']);
    expect(process.killed, isFalse);
    expect(
      result,
      const CoreProcessStopResult(stopped: true, exitConfirmed: true),
    );
  });

  test('direct lease waits for the Core to leave before killing it', () async {
    final exitCode = Completer<int>();
    final process = _FakeProcess(pid: 42, exitCode: exitCode.future);
    final lease = DirectCoreLease(
      sessionId: '0123456789abcdef0123456789abcdef',
      process: process,
      gracefulExitTimeout: const Duration(milliseconds: 500),
    );

    // What the Core does once its IPC peer is gone.
    scheduleMicrotask(() => exitCode.complete(0));
    final result = await lease.stop(const Duration(seconds: 1));

    expect(process.killed, isFalse);
    expect(
      result,
      const CoreProcessStopResult(stopped: true, exitConfirmed: true),
    );
  });

  test(
    'direct lease kills a Core that outlives the graceful timeout',
    () async {
      final process = _FakeProcess(pid: 42, exitCode: Completer<int>().future);
      final lease = DirectCoreLease(
        sessionId: '0123456789abcdef0123456789abcdef',
        process: process,
        gracefulExitTimeout: const Duration(milliseconds: 20),
      );

      final result = await lease.stop(const Duration(milliseconds: 200));

      expect(process.killed, isTrue);
      expect(result.stopped, isTrue);
      expect(result.exitConfirmed, isFalse);
    },
  );

  test('direct lease confirms an exit that follows the kill', () async {
    final exitCode = Completer<int>();
    final process = _FakeProcess(
      pid: 42,
      exitCode: exitCode.future,
      onKill: () => exitCode.complete(1),
    );
    final lease = DirectCoreLease(
      sessionId: '0123456789abcdef0123456789abcdef',
      process: process,
      gracefulExitTimeout: const Duration(milliseconds: 20),
    );

    final result = await lease.stop(const Duration(seconds: 1));

    expect(process.killed, isTrue);
    expect(result.exitConfirmed, isTrue);
  });

  test('direct lease gives a short budget half to leaving', () async {
    final exitCode = Completer<int>();
    final process = _FakeProcess(pid: 42, exitCode: exitCode.future);
    final lease = DirectCoreLease(
      sessionId: '0123456789abcdef0123456789abcdef',
      process: process,
    );

    final stop = lease.stop(const Duration(milliseconds: 400));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    exitCode.complete(0);
    final result = await stop;

    expect(process.killed, isFalse);
    expect(result.exitConfirmed, isTrue);
  });

  test('direct lease confirms the kill it makes on a short budget', () async {
    final exitCode = Completer<int>();
    final process = _FakeProcess(
      pid: 42,
      exitCode: exitCode.future,
      onKill: () => exitCode.complete(1),
    );
    final lease = DirectCoreLease(
      sessionId: '0123456789abcdef0123456789abcdef',
      process: process,
    );

    final result = await lease.stop(const Duration(milliseconds: 400));

    expect(process.killed, isTrue);
    expect(result.exitConfirmed, isTrue);
  });

  test('direct lease reports a short budget it cannot confirm', () async {
    final process = _FakeProcess(pid: 42, exitCode: Completer<int>().future);
    final lease = DirectCoreLease(
      sessionId: '0123456789abcdef0123456789abcdef',
      process: process,
    );

    final result = await lease.stop(const Duration(milliseconds: 200));

    expect(process.killed, isTrue);
    expect(result.stopped, isTrue);
    expect(result.exitConfirmed, isFalse);
  });

  test('direct lease shares one stop between its callers', () async {
    final exitCode = Completer<int>();
    final process = _FakeProcess(
      pid: 42,
      exitCode: exitCode.future,
      onKill: () => exitCode.complete(1),
    );
    final lease = DirectCoreLease(
      sessionId: '0123456789abcdef0123456789abcdef',
      process: process,
    );

    final first = lease.stop(const Duration(milliseconds: 400));
    final second = lease.stop(const Duration(milliseconds: 400));
    final results = await Future.wait([first, second]);

    expect(process.killCount, 1);
    expect(results.every((result) => result.exitConfirmed), isTrue);
  });

  test('direct lease treats a negative budget as no budget', () async {
    final process = _FakeProcess(pid: 42, exitCode: Completer<int>().future);
    final lease = DirectCoreLease(
      sessionId: '0123456789abcdef0123456789abcdef',
      process: process,
    );

    final result = await lease.stop(const Duration(seconds: -1));

    expect(process.killed, isTrue);
    expect(result.exitConfirmed, isFalse);
  });

  test('direct lease reports an unconfirmed exit after timeout', () async {
    final process = _FakeProcess(pid: 42, exitCode: Completer<int>().future);
    final launcher = DirectCoreLauncher(
      startProcess: (_, _) async => process,
      corePath: 'FlClashCore',
    );
    final lease = await launcher.start(
      sessionId: '0123456789abcdef0123456789abcdef',
      address: 'test-address',
    );

    final result = await lease.stop(Duration.zero);

    expect(result.stopped, isTrue);
    expect(result.exitConfirmed, isFalse);
  });

  test('direct lease rechecks exit after an unconfirmed timeout', () async {
    final exitCode = Completer<int>();
    final process = _FakeProcess(pid: 42, exitCode: exitCode.future);
    final launcher = DirectCoreLauncher(
      startProcess: (_, _) async => process,
      corePath: 'FlClashCore',
    );
    final lease = await launcher.start(
      sessionId: '0123456789abcdef0123456789abcdef',
      address: 'test-address',
    );

    final firstResult = await lease.stop(Duration.zero);
    exitCode.complete(0);
    final secondResult = await lease.stop(const Duration(seconds: 1));

    expect(firstResult.exitConfirmed, isFalse);
    expect(secondResult.exitConfirmed, isTrue);
  });
}

class _FakeProcess implements Process {
  @override
  final int pid;

  @override
  final Future<int> exitCode;

  @override
  final Stream<List<int>> stdout = const Stream.empty();

  @override
  final Stream<List<int>> stderr = const Stream.empty();

  bool killed = false;
  int killCount = 0;

  final void Function()? _onKill;

  _FakeProcess({
    required this.pid,
    required this.exitCode,
    void Function()? onKill,
  }) : _onKill = onKill;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    killCount++;
    _onKill?.call();
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    return super.noSuchMethod(invocation);
  }
}
