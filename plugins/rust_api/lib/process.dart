library;

import 'dart:convert';
import 'dart:io';

import 'src/rust/api/process.dart' as native;

class RunningProcessInfo {
  const RunningProcessInfo({
    required this.pid,
    required this.name,
    required this.executablePath,
  });

  final int pid;
  final String name;
  final String executablePath;

  factory RunningProcessInfo.fromJson(Map<String, Object?> json) {
    return RunningProcessInfo(
      pid: (json['pid'] as num?)?.toInt() ?? 0,
      name: json['name'] as String? ?? '',
      executablePath: json['executablePath'] as String? ?? '',
    );
  }
}

Future<List<RunningProcessInfo>> listRunningProcesses() async {
  if (!Platform.isWindows) {
    return const <RunningProcessInfo>[];
  }
  final raw = await native.runningProcessesJson();
  if (raw.isEmpty) {
    return const <RunningProcessInfo>[];
  }
  final decoded = jsonDecode(raw);
  if (decoded is! List) {
    return const <RunningProcessInfo>[];
  }
  return [
    for (final item in decoded)
      if (item is Map<String, Object?>) RunningProcessInfo.fromJson(item),
  ];
}
