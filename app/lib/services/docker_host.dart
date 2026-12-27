import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'temporary_link.dart' show findExecutable;

class DockerFailure implements Exception {
  const DockerFailure(this.message);
  final String message;
}

class SandboxSample {
  const SandboxSample({
    required this.id,
    required this.image,
    required this.running,
    required this.uptime,
    required this.cpuLimit,
    required this.memoryLimit,
    required this.pidsLimit,
    required this.isolated,
    this.cpu,
    this.memory,
    this.pids,
  });
  final String id, image, uptime;
  final bool running, isolated;
  final double cpuLimit;
  final int memoryLimit, pidsLimit;
  final double? cpu, memory;
  final int? pids;
  String get shortId => id.substring(0, 12);

  factory SandboxSample.parse(Map inspect, Map? stats) {
    double? percent(String key) =>
        double.tryParse((stats?[key] ?? '').toString().replaceAll('%', ''));
    final cpu = percent('CPUPerc');
    final memory = percent('MemPerc');
    final limit = inspect['bytes'] as int;
    final cores = (inspect['nano'] as num) / 1e9;
    final procs = inspect['pids'] as int? ?? 0;
    final isolated =
        inspect['network'] == 'none' &&
        inspect['readonly'] == true &&
        inspect['user'] == '65534:65534' &&
        inspect['privileged'] == false &&
        inspect['binds'] == 0 &&
        inspect['mounts'] == 0 &&
        (inspect['drop'] as List?)?.contains('ALL') == true &&
        (inspect['security'] as List?)?.any(
              (v) => v == 'no-new-privileges' || v == 'no-new-privileges=true',
            ) ==
            true &&
        cores > 0 &&
        limit > 0 &&
        procs > 0;
    return SandboxSample(
      id: inspect['id'] as String,
      image: inspect['image'] as String,
      running: inspect['running'] == true,
      uptime: inspect['status'] as String,
      cpuLimit: cores,
      memoryLimit: limit,
      pidsLimit: procs,
      isolated: isolated,
      cpu: cpu != null && cpu.isFinite ? cpu : null,
      memory: memory != null && memory.isFinite ? memory : null,
      pids: int.tryParse((stats?['PIDs'] ?? '').toString()),
    );
  }
}

class DockerSnapshot {
  const DockerSnapshot(
    this.version,
    this.containers, {
    this.statsAvailable = true,
  });
  final String version;
  final List<SandboxSample> containers;
  final bool statsAvailable;
}

/// An explicit local engine only. No remote endpoints, shell arguments from
/// the user, volume mounts, daemon socket mounts, or implicit image pulls.
class DockerHost {
  static const image = 'alpine:3.22';
  static const _label = 'dev.cet.workspace=isolated-v1';
  static final _id = RegExp(r'^[0-9a-f]{64}$');
  static const _inspect =
      r'''{"id":{{json .Id}},"image":{{json .Config.Image}},"user":{{json .Config.User}},"status":{{json .State.Status}},"running":{{json .State.Running}},"bytes":{{json .HostConfig.Memory}},"nano":{{json .HostConfig.NanoCpus}},"pids":{{json .HostConfig.PidsLimit}},"network":{{json .HostConfig.NetworkMode}},"readonly":{{json .HostConfig.ReadonlyRootfs}},"privileged":{{json .HostConfig.Privileged}},"binds":{{if .HostConfig.Binds}}{{len .HostConfig.Binds}}{{else}}0{{end}},"mounts":{{if .Mounts}}{{len .Mounts}}{{else}}0{{end}},"drop":{{json .HostConfig.CapDrop}},"security":{{json .HostConfig.SecurityOpt}}}''';
  final String _bin, _endpoint;
  static int _runningJobs = 0;
  DockerHost._(this._bin, this._endpoint);
  static Future<DockerHost> connect() async {
    final binary = await findExecutable(
      'docker',
      const String.fromEnvironment('CET_DOCKER'),
    );
    if (binary == null) {
      throw const DockerFailure('未找到 Docker CLI，请先安装并启动本机容器引擎。');
    }
    final requested = Platform.environment['DOCKER_HOST'];
    final host = requested != null && requested.isNotEmpty
        ? requested
        : await _run(binary, [
            'context',
            'inspect',
            '--format',
            '{{.Endpoints.docker.Host}}',
          ]);
    if (!host.startsWith('unix:///') && !host.startsWith('npipe:////./pipe/')) {
      throw const DockerFailure('只支持本机 Docker 套接字，请切换到本机上下文。');
    }
    return DockerHost._(binary, host);
  }

  static Future<String> _run(
    String bin,
    List<String> args, {
    int timeout = 10,
  }) async {
    final p = await Process.start(
      bin,
      args,
      environment: const {'DOCKER_CONTEXT': '', 'DOCKER_HOST': ''},
    );
    Future<String> read(Stream<List<int>> stream) async {
      var total = 0;
      final buf = StringBuffer();
      await for (final block in stream.transform(
        const Utf8Decoder(allowMalformed: true),
      )) {
        total += block.length;
        if (total <= 512 * 1024) buf.write(block);
      }
      if (total > 512 * 1024) throw const DockerFailure('容器数据量过大，请减少同一主机的实例数。');
      return buf.toString().trim();
    }

    try {
      final result = await Future.wait<Object>([
        p.exitCode,
        read(p.stdout),
        read(p.stderr),
      ]).timeout(Duration(seconds: timeout));
      if (result.first != 0) {
        final err = result.last.toString().toLowerCase();
        if (err.contains('no such image') ||
            err.contains('unable to find image')) {
          throw const DockerFailure('请先在本机准备 alpine:3.22 镜像。');
        }
        if (err.contains('permission denied')) {
          throw const DockerFailure('当前用户无权访问本机 Docker。');
        }
        throw const DockerFailure('Docker 未就绪或实例已结束，请检查引擎后刷新。');
      }
      return result[1] as String;
    } on TimeoutException {
      p.kill();
      throw const DockerFailure('引擎响应超时，请刷新后确认实际状态。');
    }
  }

  Future<String> _call(List<String> args, {int timeout = 10}) =>
      _run(_bin, ['--host', _endpoint, ...args], timeout: timeout);
  Future<List<String>> _ids() async {
    final result = await _call([
      'ps',
      '--all',
      '--no-trunc',
      '--filter',
      'label=$_label',
      '--format',
      '{{.ID}}',
    ]);
    return const LineSplitter().convert(result).where(_id.hasMatch).toList();
  }

  Future<DockerSnapshot> snapshot() async {
    final version = await _call(['version', '--format', '{{.Server.Version}}']);
    final ids = await _ids();
    if (ids.isEmpty) return DockerSnapshot(version, []);
    if (ids.length > 24) throw const DockerFailure('CET 实例数超过 24，请先清理闲置实例。');
    final inspection = await _call([
      'container',
      'inspect',
      '--format',
      _inspect,
      ...ids,
    ]);
    final specs = const LineSplitter()
        .convert(inspection)
        .map((line) => jsonDecode(line) as Map)
        .toList();
    final running = [
      for (final spec in specs)
        if (spec['running'] == true && ids.contains(spec['id']))
          spec['id'] as String,
    ];
    final metrics = <String, Map>{};
    bool available = true;
    if (running.isNotEmpty) {
      try {
        final raw = await _call([
          'stats',
          '--no-stream',
          '--no-trunc',
          '--format',
          '{{json .}}',
          ...running,
        ]);
        for (final line in const LineSplitter().convert(raw)) {
          final sample = jsonDecode(line) as Map;
          metrics[sample['ID'] as String] = sample;
        }
        available = running.every(metrics.containsKey);
      } on DockerFailure {
        available = false;
      }
    }
    return DockerSnapshot(version, [
      for (final spec in specs)
        if (ids.contains(spec['id']))
          SandboxSample.parse(spec, metrics[spec['id']]),
    ], statsAvailable: available);
  }

  Future<void> pull() async {
    await _call(['pull', image], timeout: 120);
  }

  Future<String> launch({bool large = false}) async {
    if ((await _ids()).length >= 8) {
      throw const DockerFailure('已有 8 个实例，请先结束闲置沙箱。');
    }
    final id = await _call([
      'run',
      '--detach',
      ..._profile(large, _label),
      '--entrypoint',
      '/bin/sleep',
      image,
      '900',
    ]);
    if (!_id.hasMatch(id)) throw const DockerFailure('未获得完整实例 ID，请刷新后核对。');
    return id;
  }

  List<String> _profile(bool large, String label) => [
    '--rm',
    '--pull',
    'never',
    '--label',
    label,
    '--network',
    'none',
    '--read-only',
    '--cap-drop',
    'ALL',
    '--security-opt',
    'no-new-privileges',
    '--user',
    '65534:65534',
    '--memory',
    large ? '256m' : '64m',
    '--cpus',
    large ? '1.0' : '0.5',
    '--pids-limit',
    '32',
    '--tmpfs',
    '/work:rw,noexec,nosuid,nodev,size=16m,mode=1777',
    '--workdir',
    '/work',
  ];

  /// Each script runs in a fresh container. Script bytes are never placed
  /// in argv or evaluated by the host. No mounts, credentials or port maps.
  Future<({int code, String output, int elapsedMs})> runScript(
    String text, {
    bool large = false,
  }) async {
    final bytes = utf8.encode(text);
    if (bytes.isEmpty || bytes.length > 16384 || bytes.contains(0)) {
      throw const DockerFailure('脚本必须为 1 至 16384 字节的文本。');
    }
    if (_runningJobs >= 2) throw const DockerFailure('已有两项容器任务运行中。');
    _runningJobs++;
    final elapsed = Stopwatch()..start();
    Directory? scratch;
    try {
      scratch = await Directory.systemTemp.createTemp('cet-job-');
      final cid = File.fromUri(scratch.uri.resolve('job.id'));
      final process = await Process.start(
        _bin,
        [
          '--host',
          _endpoint,
          'run',
          '--interactive',
          '--init',
          '--cidfile',
          cid.path,
          ..._profile(large, 'dev.cet.job=once'),
          '--log-driver',
          'none',
          '--entrypoint',
          '/bin/busybox',
          image,
          'timeout',
          '-s',
          'KILL',
          '15',
          '/bin/sh',
          '-s',
        ],
        environment: const {'DOCKER_CONTEXT': '', 'DOCKER_HOST': ''},
      );
      Future<String> capped(Stream<List<int>> stream) async {
        final bytes = <int>[];
        var clipped = false;
        await for (final chunk in stream) {
          final left = 32768 - bytes.length;
          if (chunk.length > left) clipped = true;
          if (left > 0) bytes.addAll(chunk.take(left));
        }
        final decoded = utf8
            .decode(bytes, allowMalformed: true)
            .replaceAll(RegExp(r'[\x00-\x08\x0b-\x1f\x7f]'), '');
        return clipped ? '$decoded\n[仅显示前 32 KiB]' : decoded;
      }

      Future<void> write() async {
        try {
          process.stdin.add(bytes);
          await process.stdin.close();
        } on IOException {
          // The runtime may reject the image before accepting stdin.
        }
      }

      try {
        final result = await Future.wait<Object?>([
          process.exitCode,
          capped(process.stdout),
          capped(process.stderr),
          write(),
        ]).timeout(const Duration(seconds: 22));
        final code = result.first as int;
        if (code == 125) throw const DockerFailure('Docker 启动失败，请检查本机镜像和引擎。');
        final output = [
          result[1] as String,
          result[2] as String,
        ].where((s) => s.isNotEmpty).join('\n').trimRight();
        return (
          code: code,
          output: output,
          elapsedMs: elapsed.elapsedMilliseconds,
        );
      } on TimeoutException {
        process.kill();
        // The CLI may time out before the engine disconnects. Only stop
        // the exact container created by this run, never a name or prefix.
        try {
          final id = (await cid.readAsString()).trim();
          if (_id.hasMatch(id)) {
            await _call(['stop', '--time', '0', id], timeout: 4);
          }
        } catch (_) {
          throw const DockerFailure('任务超时，无法确认容器已停止，请检查本机 Docker。');
        }
        throw const DockerFailure('容器响应超时，任务已停止。');
      }
    } finally {
      _runningJobs--;
      if (scratch != null) {
        try {
          await scratch.delete(recursive: true);
        } on FileSystemException {
          // The isolated directory only contains the public container ID.
        }
      }
    }
  }

  Future<void> _managed(String id) async {
    if (!_id.hasMatch(id) || !(await _ids()).contains(id)) {
      throw const DockerFailure('该实例已结束，或不属于 CET。');
    }
  }

  Future<void> verify(String id) async {
    await _managed(id);
    final value = await _call([
      'exec',
      '--user',
      '65534:65534',
      id,
      '/bin/sh',
      '-ec',
      r'''
test "$(id -u)" = 65534
test "$(cat /sys/class/net/lo/type)" = 772
test "$(ls /sys/class/net)" = lo
test ! -e /var/run/docker.sock
grep -q '^NoNewPrivs:[[:space:]]*1' /proc/self/status
grep -q '^CapEff:[[:space:]]*0000000000000000' /proc/self/status
grep -q ' / [^ ]* ro[, ]' /proc/mounts
file=$(mktemp /work/cet.XXXXXX)
trap 'rm -f "$file"' EXIT
dd if=/dev/zero of="$file" bs=1024 count=1024 2>/dev/null
test "$(wc -c < "$file")" -eq 1048576
echo checked''',
    ]);
    if (value != 'checked') throw const DockerFailure('隔离自检未通过。');
  }

  Future<void> stop(String id) async {
    await _managed(id);
    await _call(['stop', '--time', '2', id]);
  }
}
