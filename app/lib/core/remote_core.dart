import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../app/container_paths.dart';
import '../data/models.dart';
import 'cet_core.dart';
import 'protocol.dart';
import 'rpc_transport.dart';

class _Peer {
  _Peer(this.label, this.kind, this.transport, this.expectedId);
  final String label, kind;
  final RpcTransport transport;
  String? expectedId;
  Json? workspace;

  /// 上一次成功拉取时解析好的快照。合并多个节点时直接复用，避免每秒把
  /// 整个工作区 JSON 再编码/解码一遍。
  MeshSnapshot? snapshot;
  String? error;
  DateTime? lastSeen;
  Duration retryAfter = Duration.zero;
  int failures = 0;

  /// 最近一次成功拉取的往返耗时；失败时保留上次成功读数供诊断。
  Duration? latency;
  Future<void>? refreshing;
  String get id => expectedId ?? label;
  bool get online => workspace != null && error == null;
  bool get configuredOwner {
    final value = workspace?['access'];
    return value is Map && value['role'] == 'owner';
  }

  CoreAccess get access {
    if (!online) return const CoreAccess('offline');
    final value = workspace!['access'] as Map;
    return CoreAccess(
      value['role'] as String,
      podId: value['pod_id'] as String?,
      permissions: (value['permissions'] as Map?)?.cast<String, bool>(),
    );
  }
}

String _requiredString(Object? value, String field) {
  if (value is String && value.trim().isNotEmpty) return value.trim();
  throw FormatException('$field 必须是非空字符串');
}

/// Parses a client config into unconnected peers. Shared by startup and by
/// hot-loading a freshly paired connection.
Future<List<_Peer>> _loadPeers(
  String configPath, {
  String? labelOverride,
  int existing = 0,
  TargetPlatform? platform,
}) async {
  final peers = <_Peer>[];
  final decoded = jsonDecode(await readSmallFile(configPath, 65536));
  if (decoded is! Map) {
    throw const FormatException('客户端配置必须是 JSON 对象');
  }
  final config = decoded;
  if (config['version'] != 1) {
    throw const FormatException('客户端配置需要 version: 1');
  }
  final rawEntries = config['connections'];
  if (rawEntries is! List) {
    throw const FormatException('客户端配置需要 connections 数组');
  }
  final entries = rawEntries;
  if (entries.isEmpty || entries.length > 16) {
    throw const FormatException('需要 1–16 个连接');
  }
  String path(Object? value) {
    if (value is! String || value.trim().isEmpty) {
      throw const FormatException('缺少配置路径');
    }
    return File(configPath).absolute.parent.uri
        .resolveUri(Uri.file(currentContainerPath(value.trim())))
        .toFilePath();
  }

  for (final entry in entries) {
    if (entry is! Map) {
      throw const FormatException('每个连接必须是 JSON 对象');
    }
    final e = entry.cast<String, dynamic>();
    final rawLabel = e['label'];
    final label = labelOverride != null && labelOverride.trim().isNotEmpty
        ? labelOverride.trim()
        : rawLabel is String && rawLabel.trim().isNotEmpty
        ? rawLabel.trim()
        : '节点 ${existing + peers.length + 1}';
    final kind = e['transport'];
    final RpcTransport transport;
    if (kind == 'daemon') {
      transport = LocalRpcTransport(
        path(e['data_dir']),
        tokenFile: e['token_file'] == null ? null : path(e['token_file']),
      );
    } else if (kind == 'quic') {
      final peerFile = path(e['peer_file']);
      final meshKey = path(e['mesh_key']);
      final tokenFile = path(e['token_file']);
      final relay = e['relay'] == null
          ? null
          : _requiredString(e['relay'], 'relay');
      transport =
          (Platform.isAndroid ||
              Platform.isIOS ||
              platform == TargetPlatform.android ||
              platform == TargetPlatform.iOS)
          ? MobileRpcTransport({
              'peer_file': peerFile,
              'mesh_key': meshKey,
              'token_file': tokenFile,
              'lan': e['lan'] == true,
              'relay': ?relay,
            })
          : StdioRpcTransport(path(e['executable']), [
              '--peer', peerFile,
              '--mesh-key', meshKey,
              '--token-file', tokenFile,
              // LAN discovery only resolves addresses and remains opt-in.
              if (e['lan'] == true) '--lan',
              if (relay != null) ...['--relay', relay],
            ]);
    } else {
      throw const FormatException('transport 仅支持 daemon / quic');
    }
    final expectedId = e['node_id'];
    if (expectedId != null &&
        (expectedId is! String || expectedId.trim().isEmpty)) {
      throw const FormatException('node_id 必须是非空字符串');
    }
    peers.add(
      _Peer(
        label,
        kind,
        transport,
        expectedId is String ? expectedId.trim() : null,
      ),
    );
  }
  return peers;
}

/// Opens daemon clients without taking the daemon's runtime lock. A config can
/// combine loopback daemons and persistent Rust QUIC clients in one control panel.
Future<CetCore> openRemoteCore({
  String? dataDir,
  String? configFile,
  int pollMs = 1000,
  // Route by OS rather than Flutter's UI theme platform. Tests can explicitly
  // select the native boundary without a physical device.
  TargetPlatform? platform,
}) async {
  final peers = <_Peer>[];
  final configPath = configFile?.trim();
  if (configPath != null && configPath.isNotEmpty) {
    peers.addAll(await _loadPeers(configPath, platform: platform));
  } else {
    if (dataDir == null || dataDir.isEmpty) {
      throw ArgumentError('daemon 模式需要 CET_DATA_DIR 或 CET_CONNECTIONS');
    }
    peers.add(_Peer('本机 daemon', 'daemon', LocalRpcTransport(dataDir), null));
  }
  final core = RemoteMeshCore._(peers, platform);
  try {
    await Future.wait(peers.map(core._refresh));
    if (!peers.any((p) => p.online)) throw StateError('未能连接任何节点，请检查服务、配置与令牌');
    core._validateUnique();
    core._timer = Timer.periodic(
      Duration(milliseconds: pollMs.clamp(250, 60000)),
      (_) => core.pump(),
    );
    return core;
  } catch (_) {
    await core.dispose();
    rethrow;
  }
}

/// Cores that can take a new connection while running (no restart).
abstract interface class ConnectionAdder {
  /// Connects every entry of [configFile] or none: a node that is unreachable,
  /// duplicated, or fails identity/protocol checks rolls the whole batch back.
  Future<void> addConnections(String configFile, {String? label});
}

/// Cores that can reconnect every peer now instead of waiting for backoff.
abstract interface class ConnectionRetrier {
  /// Whether the current backend can retry connections on demand.
  bool get canRetryConnections;

  /// Clears the backoff and refreshes every peer. Returns the labels of peers
  /// that are still offline after the attempt, so the caller can report them.
  Future<List<String>> retryConnections();
}

/// Keep the embedded owner runtime while adding paired devices at runtime.
Future<JsonCore> openLocalMeshCore(
  JsonCore local, {
  int pollMs = 1000,
  String? connectionRegistryPath,
}) async {
  final peer = _Peer('本机', 'local', _EmbeddedTransport(local), null);
  final core = RemoteMeshCore._([peer], null);
  core._registryPath = connectionRegistryPath;
  try {
    await core._refresh(peer);
    if (!peer.online) throw StateError('本机核心未能提供工作区');
    await core._restoreConnections();
    core._timer = Timer.periodic(
      Duration(milliseconds: pollMs.clamp(250, 60000)),
      (_) => core.pump(),
    );
    return core;
  } catch (_) {
    await core.dispose();
    rethrow;
  }
}

class _EmbeddedTransport extends RpcTransport {
  _EmbeddedTransport(this.core);
  final JsonCore core;
  @override
  Future<CmdResult> call(Map<String, Object?> action) {
    if (action['op'] == 'query') {
      return core.query((action['query'] as Map).cast<String, Object?>());
    }
    if (action['op'] == 'command') {
      return core.dispatchJson(
        (action['command'] as Map).cast<String, Object?>(),
      );
    }
    return Future.value(CmdResult.error('invalid_argument', '不支持的本机请求'));
  }

  @override
  Future<void> close() => core.dispose();
}

class RemoteMeshCore implements JsonCore, ConnectionAdder, ConnectionRetrier {
  RemoteMeshCore._(this._peers, this._platform);
  final List<_Peer> _peers;
  final TargetPlatform? _platform;
  final _events = StreamController<CoreEvent>.broadcast();
  Timer? _timer;
  bool _closed = false;
  final _clock = Stopwatch()..start();
  final _retryJitter = Random();
  String? _registryPath;
  final _savedConnections = <String, Map<String, dynamic>>{};
  Future<void> _registryWrite = Future.value();
  int _restoreWarnings = 0;

  Future<void> _restoreConnections() async {
    final path = _registryPath;
    if (path == null || !File(path).existsSync()) return;
    try {
      if (FileSystemEntity.typeSync(path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw const FormatException('连接记录不是普通文件');
      }
      final decoded = jsonDecode(await readSmallFile(path, maxRpcFrame)) as Map;
      final entries = decoded['connections'];
      if (decoded['version'] != 1 || entries is! List || entries.length > 15) {
        throw const FormatException('连接记录格式无效');
      }
      for (final raw in entries) {
        final record = (raw as Map).cast<String, dynamic>();
        final source = currentContainerPath(record['path'] as String);
        record['path'] = source;
        if (!File(source).isAbsolute) throw const FormatException('连接路径无效');
        _savedConnections[source] = record;
        List<_Peer> fresh = [];
        try {
          fresh = await _loadPeers(
            source,
            labelOverride: record['label'] as String?,
            existing: _peers.length,
            platform: _platform,
          );
          if (_peers.length + fresh.length > 16) {
            throw const FormatException('连接数量超限');
          }
          final cached = record['peers'];
          final known = _peers.map((p) => p.id).toSet();
          for (var i = 0; i < fresh.length; i++) {
            final p = fresh[i];
            if (cached is List && i < cached.length && cached[i] is Map) {
              final saved = cached[i] as Map;
              final nodeId = saved['node_id'];
              if (nodeId is String && nodeId.isNotEmpty) {
                p.expectedId ??= nodeId;
              }
              try {
                final workspace = (saved['workspace'] as Map)
                    .cast<String, dynamic>();
                final info = CoreInfo.fromJson(
                  (workspace['core'] as Map).cast(),
                );
                final snapshot = MeshSnapshot.fromJson(
                  (workspace['snapshot'] as Map).cast(),
                );
                if (!info.isLive ||
                    info.protocolVersion != kProtocolVersion ||
                    snapshot.nodes.length != 1 ||
                    snapshot.nodes.single.id != p.expectedId ||
                    workspace['node_id'] != p.expectedId ||
                    ![
                      'owner',
                      'tenant',
                      'viewer',
                    ].contains((workspace['access'] as Map)['role'])) {
                  throw const FormatException('缓存身份无效');
                }
                p.workspace = workspace;
                p.snapshot = snapshot;
                p.lastSeen = DateTime.tryParse('${saved['last_seen'] ?? ''}');
              } catch (_) {
                /* Still retry the pinned connection without a cache. */
              }
            }
            if (!known.add(p.id)) throw const FormatException('重复连接');
            p.error = '等待重新连接';
          }
          _peers.addAll(fresh);
          for (final p in fresh) {
            unawaited(_refresh(p));
          }
        } catch (_) {
          _restoreWarnings++;
          await Future.wait(fresh.map((p) => p.transport.close()));
        }
      }
    } catch (_) {
      _restoreWarnings++;
    }
  }

  Map<String, dynamic>? _cachedWorkspace(_Peer p) {
    final workspace = p.workspace;
    if (workspace == null) return null;
    return {
      ...workspace,
      'snapshot': {
        ...(workspace['snapshot'] as Map).cast<String, dynamic>(),
        'jobs': [],
        'approvals': [],
        'events': [],
        'endpoints': [],
      },
    };
  }

  Future<void> _rememberConnections(
    String source,
    String? label,
    List<_Peer> peers,
  ) async {
    final path = _registryPath;
    if (path == null) return;
    final previous = _registryWrite;
    final done = Completer<void>();
    _registryWrite = done.future;
    try {
      await previous;
      final record = <String, dynamic>{
        'path': File(source).absolute.path,
        'label': label,
        'peers': [
          for (final p in peers)
            {
              'node_id': p.id,
              'last_seen': p.lastSeen?.toIso8601String(),
              'workspace': _cachedWorkspace(p),
            },
        ],
      };
      final next = {..._savedConnections, record['path'] as String: record};
      var encoded = jsonEncode({
        'version': 1,
        'connections': next.values.toList(),
      });
      if (utf8.encode(encoded).length > maxRpcFrame) {
        for (final record in next.values) {
          for (final peer in record['peers'] as List) {
            (peer as Map).remove('workspace');
          }
        }
        encoded = jsonEncode({
          'version': 1,
          'connections': next.values.toList(),
        });
      }
      final parent = File(path).parent..createSync(recursive: true);
      final staging = await parent.createTemp('cet-connections-');
      try {
        final file = File('${staging.path}/registry.json');
        await file.writeAsString(encoded, flush: true);
        if (!Platform.isWindows && !Platform.isAndroid && !Platform.isIOS) {
          final result = await Process.run('chmod', ['600', file.path]);
          if (result.exitCode != 0) throw const FileSystemException('无法保护连接记录');
        }
        await file.rename(path);
      } finally {
        await staging.delete(recursive: true);
      }
      _savedConnections
        ..clear()
        ..addAll(next);
    } finally {
      done.complete();
    }
  }

  @override
  CoreInfo get info {
    final source =
        _peers.firstWhere((p) => p.workspace != null).workspace!['core'] as Map;
    return CoreInfo.fromJson({
      ...source.cast<String, dynamic>(),
      'name': _peers.any((p) => p.kind == 'local')
          ? source['name']
          : 'cet-client',
      'note': _peers.any((p) => p.kind == 'local')
          ? '真实本机 · ${_peers.length - 1} 个远端连接${_restoreWarnings > 0 ? ' · $_restoreWarnings 个配置待修复' : ''} · 授权由目标节点校验'
          : 'daemon / QUIC 客户端 · ${_peers.length} 个连接 · 授权由目标节点校验',
    });
  }

  @override
  List<CoreConnection> get connections => [
    for (final p in _peers)
      CoreConnection(
        nodeId: p.id,
        label: p.label,
        transport: p.kind,
        role: p.access.role,
        online: p.online,
        lastSeen: p.lastSeen,
        error: p.error,
        sharingEnabled: p.online
            ? (p.workspace!['snapshot'] as Map)['sharing_enabled'] as bool
            : null,
        latency: p.latency,
        failures: p.failures,
        nextRetry: p.online
            ? null
            : (p.retryAfter > _clock.elapsed
                  ? p.retryAfter - _clock.elapsed
                  : Duration.zero),
      ),
  ];
  @override
  CoreAccess accessFor(String nodeId) =>
      _peers.where((p) => p.id == nodeId).firstOrNull?.access ??
      const CoreAccess('none');
  Capabilities capabilitiesFor(String nodeId) {
    final peer = _peers
        .where((p) => p.id == nodeId && p.workspace != null)
        .firstOrNull;
    if (peer == null) return Capabilities.none;
    return CoreInfo.fromJson(
      (peer.workspace!['core'] as Map).cast<String, dynamic>(),
    ).capabilities;
  }

  @override
  Stream<CoreEvent> get events => _events.stream;

  @override
  bool get canRetryConnections => true;

  /// A suspended app may return on a different network. Refresh remote peers
  /// without waiting for their old backoff or restarting healthy transports.
  Future<void> refreshAfterResume() async {
    if (_closed) return;
    final refreshes = <Future<void>>[];
    for (final peer in _peers) {
      if (peer.kind == 'local') continue;
      peer.retryAfter = Duration.zero;
      refreshes.add(_refresh(peer));
    }
    await Future.wait(refreshes);
  }

  @override
  Future<List<String>> retryConnections() async {
    if (_closed) throw StateError('客户端已关闭');
    for (final peer in _peers) {
      peer.retryAfter = Duration.zero;
      peer.failures = 0;
    }
    await Future.wait(_peers.map(_refresh));
    if (_closed) return const [];
    _events.add(SnapshotEvent(_combined()));
    return [
      for (final peer in _peers)
        if (!peer.online) peer.label,
    ];
  }

  @override
  Future<void> addConnections(String configFile, {String? label}) async {
    if (_closed) throw StateError('客户端已关闭');
    final path = configFile.trim();
    if (path.isEmpty) throw const FormatException('缺少连接配置路径');
    final fresh = await _loadPeers(
      path,
      labelOverride: label,
      existing: _peers.length,
      platform: _platform,
    );
    Future<void> rollback() async {
      _peers.removeWhere(fresh.contains);
      await Future.wait(fresh.map((p) => p.transport.close()));
    }

    if (_peers.length + fresh.length > 16) {
      await rollback();
      throw const FormatException('最多同时管理 16 个连接');
    }
    final known = _peers.map((p) => p.expectedId).whereType<String>().toSet();
    if (fresh.any(
      (p) => p.expectedId != null && known.contains(p.expectedId),
    )) {
      await rollback();
      throw const FormatException('该节点已在连接列表中');
    }
    _peers.addAll(fresh);
    try {
      await Future.wait(fresh.map(_refresh));
      final failed = fresh.where((p) => !p.online).toList();
      if (failed.isNotEmpty) {
        throw StateError(failed.first.error ?? '无法连接新节点');
      }
      _validateUnique();
      if (_closed) throw StateError('客户端已关闭');
      await _rememberConnections(path, label, fresh);
    } catch (_) {
      await rollback();
      if (!_closed) _events.add(SnapshotEvent(_combined()));
      rethrow;
    }
    if (!_closed) _events.add(SnapshotEvent(_combined()));
  }

  void _validateUnique() {
    final ids = <String>{};
    for (final peer in _peers.where((p) => p.workspace != null)) {
      if (!ids.add(peer.id)) {
        throw const FormatException('配置包含重复节点；每个节点仅配置一个身份');
      }
    }
  }

  Future<void> _refresh(_Peer peer) {
    if (_closed) return Future.value();
    if (peer.refreshing != null) return peer.refreshing!;
    final task = _fetch(peer);
    peer.refreshing = task;
    return task.whenComplete(() => peer.refreshing = null);
  }

  Future<void> _fetch(_Peer peer) async {
    late final CmdResult result;
    final watch = Stopwatch()..start();
    try {
      result = await peer.transport.call({
        'op': 'query',
        'query': {'type': 'workspace'},
      });
    } catch (_) {
      _markFailure(peer, '连接失败');
      return;
    }
    final latency = watch.elapsed;
    if (_closed) return;
    try {
      if (!result.ok) throw StateError(result.errorMessage ?? '连接失败');
      final workspace = (result.data as Map).cast<String, dynamic>();
      final id = workspace['node_id'] as String;
      final info = CoreInfo.fromJson((workspace['core'] as Map).cast());
      if (!info.isLive || info.protocolVersion != kProtocolVersion) {
        throw const FormatException('真实核心协议不兼容');
      }
      if (peer.expectedId != null && id != peer.expectedId) {
        throw const FormatException('节点身份改变，已停止同步');
      }
      if (_peers.any((p) => p != peer && p.workspace != null && p.id == id)) {
        throw const FormatException('重复节点配置');
      }
      final snapshot = MeshSnapshot.fromJson(
        (workspace['snapshot'] as Map).cast(),
      );
      if (snapshot.nodes.length != 1 || snapshot.nodes.single.id != id) {
        throw const FormatException('节点快照身份无效');
      }
      final role = (workspace['access'] as Map)['role'];
      if (!['owner', 'viewer', 'tenant'].contains(role)) {
        throw const FormatException('权限标识无效');
      }
      peer.expectedId = id;
      peer.workspace = workspace;
      peer.snapshot = snapshot;
      peer.lastSeen = DateTime.now();
      peer.error = null;
      peer.failures = 0;
      peer.retryAfter = Duration.zero;
      peer.latency = latency;
    } catch (_) {
      final message = result.ok ? '身份或协议校验失败' : (result.errorMessage ?? '连接失败');
      _markFailure(peer, message, emitSnapshot: false);
    }
    _events.add(SnapshotEvent(_combined()));
    final snapshot = peer.snapshot;
    if (peer.online && snapshot != null) {
      _events.add(
        MetricsEvent(
          at: peer.lastSeen!,
          nodes: [
            for (final n in snapshot.nodes)
              NodeMetrics(
                id: n.id,
                cpu: n.cpu,
                mem: n.mem,
                gpu: n.gpu,
                netDownMbps: n.netDownMbps,
                netUpMbps: n.netUpMbps,
              ),
          ],
          pods: const [],
          jobs: const [],
        ),
      );
    }
  }

  void _markFailure(_Peer peer, String message, {bool emitSnapshot = true}) {
    if (_closed) return;
    final changed = peer.error != message || peer.online;
    peer.error = message;
    peer.failures = (peer.failures + 1).clamp(1, 5);
    final limitMs = (1000 << peer.failures).clamp(2000, 30000);
    final spread = limitMs ~/ 5;
    // Spread peer retries after a shared outage. Use monotonic time so
    // changes to the wall clock cannot stall reconnection.
    peer.retryAfter =
        _clock.elapsed +
        Duration(milliseconds: limitMs - _retryJitter.nextInt(spread));
    if (changed) {
      _events.add(CoreErrorEvent('connection', '${peer.label}：$message'));
    }
    if (emitSnapshot) _events.add(SnapshotEvent(_combined()));
  }

  MeshSnapshot _combined() {
    final nodes = <MeshNode>[];
    final jobs = <Job>[];
    final approvals = <ApprovalRequest>[];
    final events = <ActivityEvent>[];
    var sharing = false;
    final local = _peers.where((p) => p.kind == 'local').firstOrNull;
    for (final peer in _peers) {
      final snapshot = peer.snapshot;
      if (snapshot == null) continue;
      // A loopback transport only identifies the local node when its
      // credential is owner-scoped. A tenant/viewer daemon is a remote view
      // and must not become the UI's "本机" by accident.
      final isSelf = local != null
          ? identical(peer, local) && peer.configuredOwner
          : peer.kind == 'daemon' && peer.configuredOwner;
      for (final node in snapshot.nodes) {
        // An unreachable peer cannot refresh a reading. Keep the values for
        // inspection, but stop claiming they are measured: a stale bar would
        // look live.
        if (!peer.online) {
          for (final pod in node.pods) {
            pod.measured = false;
          }
        }
        // 只覆盖**传输层确实知道**的部分：
        //   - 离线是确定的；
        //   - loopback daemon 的 via 是本机回环 RPC（这是传输事实）。
        // 链路类型（直连/中继/未测量）与 rtt/loss/nat/why_not_direct 都来自
        // 核心上报，这里一律保留：本机节点报 pending（未测量），把它改写成
        // 「局域网直连」等于凭空造一个不存在的测量值。
        node
          ..isSelf = isSelf
          ..online = peer.online;
        if (!peer.online) {
          node.path = PathInfo(
            kind: PathKind.offline,
            natSelf: '未测量',
            natPeer: '未测量',
          );
        } else if (peer.kind != 'quic') {
          node.path = PathInfo(
            kind: node.path.kind,
            via: peer.kind == 'local' ? '应用内核心' : '本机 loopback RPC',
            natSelf: node.path.natSelf,
            natPeer: node.path.natPeer,
            rttMs: node.path.rttMs,
            lossPct: node.path.lossPct,
            bandwidthMbps: node.path.bandwidthMbps,
            standby: node.path.standby,
            switchesLastHour: node.path.switchesLastHour,
            whyNotDirect: node.path.whyNotDirect,
          );
        }
      }
      nodes.addAll(snapshot.nodes);
      jobs.addAll(snapshot.jobs);
      if (peer.online) {
        approvals.addAll(snapshot.approvals);
        sharing |= snapshot.sharingEnabled;
      }
      events.addAll(snapshot.events);
    }
    events.sort((a, b) => b.time.compareTo(a.time));
    return MeshSnapshot(
      sharingEnabled: local?.snapshot?.sharingEnabled ?? sharing,
      nodes: nodes,
      jobs: jobs,
      approvals: approvals,
      events: events.take(100).toList(),
      endpoints: local?.snapshot?.endpoints ?? const [],
    );
  }

  @override
  Future<MeshSnapshot> snapshot() async => _combined();
  @override
  void pump() {
    if (_closed) return;
    final now = _clock.elapsed;
    for (final peer in _peers) {
      if (now >= peer.retryAfter) unawaited(_refresh(peer));
    }
  }

  _Peer? _route(Map<String, Object?> value) {
    final nodeId = value['_node_id'] ?? value['node_id'];
    final pod = value['pod_id'];
    final job = value['job_id'];
    final approval = ['approve', 'reject'].contains(value['type'])
        ? value['id']
        : null;
    final matches = _peers.where((p) {
      if (p.workspace == null) return false;
      if (nodeId != null) return p.id == nodeId;
      final s = p.workspace!['snapshot'] as Map;
      if (pod != null) {
        return (s['nodes'] as List).any(
          (n) => (n['pods'] as List).any((v) => v['id'] == pod),
        );
      }
      if (job != null) return (s['jobs'] as List).any((v) => v['id'] == job);
      if (approval != null) {
        return (s['approvals'] as List).any((v) => v['id'] == approval);
      }
      return _peers.length == 1;
    }).toList();
    if (matches.length == 1) return matches.single;
    if (nodeId == null && pod == null && job == null && approval == null) {
      // Existing self-management actions keep their local owner target after
      // another device is joined. Remote-only aggregates remain explicit.
      return _peers
          .where((p) => p.kind == 'local' && p.access.owner)
          .firstOrNull;
    }
    return null;
  }

  @override
  Future<CmdResult> query(Map<String, Object?> query) =>
      _invoke('query', query);
  @override
  Future<CmdResult> dispatch(Command command) => dispatchJson(command.toJson());
  @override
  Future<CmdResult> dispatchJson(Map<String, Object?> command) async {
    if (['recall_all', 'resume_sharing'].contains(command['type'])) {
      final targets = _peers.where((p) => p.online && p.access.owner).toList();
      if (targets.isEmpty) {
        final hasOfflineOwner = _peers.any(
          (p) => p.workspace != null && p.configuredOwner && !p.online,
        );
        return CmdResult.error(
          hasOfflineOwner ? 'offline' : 'forbidden',
          hasOfflineOwner ? '没有在线的 owner 节点' : '没有可管理的 owner 节点',
        );
      }
      final results = await Future.wait(
        targets.map((p) => _invoke('command', {...command, '_node_id': p.id})),
      );
      final errors = [
        for (var i = 0; i < results.length; i++)
          if (!results[i].ok) '${targets[i].label}: ${results[i].errorMessage}',
      ];
      return errors.isEmpty
          ? CmdResult.success
          : CmdResult.error('partial_failure', errors.join('\n'));
    }
    return _invoke('command', command);
  }

  Future<CmdResult> _invoke(String op, Map<String, Object?> value) async {
    if (_closed) return CmdResult.error('closed', '客户端已关闭');
    final peer = _route(value);
    if (peer == null) return CmdResult.error('target', '目标不明确或不在当前授权范围');
    if (!peer.online) return CmdResult.error('offline', '节点离线，写操作不会排队或自动重试');
    final payload = Map<String, Object?>.of(value)..remove('_node_id');
    late final CmdResult result;
    try {
      result = await peer.transport.call({'op': op, op: payload});
    } catch (_) {
      _markFailure(peer, '连接失败');
      return CmdResult.error('transport', '连接失败；写操作不会自动重试');
    }
    // Keystrokes and in-flight chunks already carry an acknowledgement. They
    // do not change the workspace, so avoid an extra QUIC round trip per input.
    const noSnapshot = {
      'terminal_write',
      'terminal_resize',
      'remote_input',
      'write_upload_chunk',
      'write_upload_chunks',
    };
    if (op == 'command' && result.ok && !noSnapshot.contains(payload['type'])) {
      // A poll already in flight may predate the mutation. Fetch once after it.
      if (peer.refreshing != null) await peer.refreshing;
      await _refresh(peer);
    }
    if (['transport', 'unauthorized', 'recalled'].contains(result.errorCode)) {
      _markFailure(peer, result.errorMessage ?? '连接已拒绝');
    }
    return result;
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    _timer?.cancel();
    await Future.wait(_peers.map((p) => p.transport.close()));
    await _events.close();
  }
}
