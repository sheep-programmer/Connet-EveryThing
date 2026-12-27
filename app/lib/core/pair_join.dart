import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import 'bundled_cli.dart';

/// Short-code alphabet shared with the Rust core (no 0/O/1/I/L).
const _alphabet = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
const _codeLength = 8;
const _joinDeadline = Duration(seconds: 60);

typedef ProcessRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
);

Future<ProcessResult> _runProcess(String executable, List<String> arguments) =>
    Process.run(executable, arguments, runInShell: false);

/// POSIX root, Windows drive (`C:\\` / `C:/`) or UNC path. Relative paths would
/// resolve against whatever directory the GUI was launched from.
bool _isAbsolute(String path) =>
    path.startsWith('/') ||
    path.startsWith(r'\\') ||
    RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path);

String _join(String dir, String name) {
  final separator = dir.contains(r'\') && !dir.contains('/') ? r'\' : '/';
  return dir.endsWith('/') || dir.endsWith(r'\')
      ? '$dir$name'
      : '$dir$separator$name';
}

/// Uppercase the code and drop separators, exactly like the Rust core.
String normalizeShortCode(String input) =>
    input.replaceAll(RegExp(r'[\s-]'), '').toUpperCase();

bool isValidShortCode(String input) {
  final code = normalizeShortCode(input);
  return code.length == _codeLength && code.split('').every(_alphabet.contains);
}

/// `ABCD-EFGH` for display; empty until the input is complete.
String formatShortCode(String input) {
  final code = normalizeShortCode(input);
  if (code.length <= _codeLength ~/ 2) return code;
  return '${code.substring(0, _codeLength ~/ 2)}-${code.substring(_codeLength ~/ 2)}';
}

class JoinOutcome {
  const JoinOutcome.ok(this.message, {this.connectionsPath, this.publicKey})
    : ok = true;
  const JoinOutcome.failed(this.message)
    : ok = false,
      connectionsPath = null,
      publicKey = null;

  final bool ok;
  final String message;
  final String? connectionsPath;
  final String? publicKey;
}

/// Private files, public-key binding and retry safety stay in Rust. Mobile
/// clients use the in-process Rust implementation. Desktop uses the bundled CLI.
class PairJoinService {
  PairJoinService({
    ProcessRunner? run,
    this.deadline = _joinDeadline,
    bool? android,
  }) : _run = run ?? _runProcess,
       isMobile = Platform.isAndroid || Platform.isIOS || android == true;

  final ProcessRunner _run;
  final Duration deadline;
  final bool isMobile;
  static const _mobile = MethodChannel('dev.cet.cet_app/mesh_client');

  Future<({String keyFile, String outputRoot})> privatePaths() async {
    final path = await const MethodChannel('dev.cet.cet_app/host')
        .invokeMethod<String>('applicationFilesDirectory');
    if (path == null || !path.startsWith('/')) throw StateError('私有目录不可用');
    // Native code resolves filesDir aliases and pins the directory descriptor.
    // Keep Dart limited to the OS-provided display path.
    final root = path.endsWith('/') ? path.substring(0, path.length - 1) : path;
    return (
      keyFile: '$root/cet/client/identity.key',
      outputRoot: '$root/cet/client/pairings',
    );
  }

  Future<JoinOutcome> _native(
    String method,
    Map<String, Object?> options,
  ) async {
    try {
      final text = await _mobile
          .invokeMethod<String>(method, options)
          .timeout(deadline);
      if (text == null || utf8.encode(text).length > 65536) {
        throw const FormatException('invalid result');
      }
      final value = jsonDecode(text) as Map;
      if (value['ok'] != true) {
        return JoinOutcome.failed(
          value['error'] is Map && (value['error'] as Map)['code'] == 'denied'
              ? '配对被拒绝：请检查短码、邀请有效期和绑定的本机公钥'
              : '原生配对未完成；请保留原密钥和输出目录后重试',
        );
      }
      if (method == 'generateKey') {
        final key = value['public_key'];
        if (key is! String || !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(key)) {
          throw const FormatException('invalid key');
        }
        return JoinOutcome.ok('已生成或恢复本机身份，私钥保留在应用私有目录。', publicKey: key);
      }
      final path = value['connections_file'];
      if (path is! String || !path.startsWith('/')) {
        throw const FormatException('invalid path');
      }
      return JoinOutcome.ok('配对成功，凭据已保存到应用私有目录。', connectionsPath: path);
    } on TimeoutException {
      // The native operation may have consumed the code. It saves the token
      // first, so retrying the same paths recovers the same grant.
      return const JoinOutcome.failed('配对超时：请保留原密钥、短码和输出目录重试，避免丢失已保存的授权');
    } on Object {
      return const JoinOutcome.failed('原生配对未完成；请检查节点地址与私有文件后重试');
    }
  }

  static String? _absolute(String label, String value) {
    final path = value.trim();
    if (path.isEmpty) return '请填写$label';
    if (!_isAbsolute(path)) return '$label 必须是绝对路径';
    return null;
  }

  /// Generates a device key. Only the public key is surfaced.
  Future<JoinOutcome> generateKey({
    required String executable,
    required String keyFile,
  }) async {
    if (isMobile) {
      return _native('generateKey', {
        if (keyFile.trim().isNotEmpty) 'key_file': keyFile.trim(),
      });
    }
    final cli = executable.trim().isEmpty
        ? defaultCetCliPath()
        : executable.trim();
    final bad = _absolute('CLI 路径', cli) ?? _absolute('私钥文件', keyFile);
    if (bad != null) return JoinOutcome.failed(bad);
    final ProcessResult result;
    try {
      result = await _run(cli, ['keygen', keyFile.trim()]).timeout(deadline);
    } on TimeoutException {
      return const JoinOutcome.failed('生成密钥超时');
    } on Object {
      return const JoinOutcome.failed('无法启动 cet，请检查 CLI 路径');
    }
    final key = '${result.stdout}'.trim();
    if (result.exitCode != 0 || key.isEmpty) {
      return JoinOutcome.failed(_reason(result, '生成密钥失败（私钥文件不能已存在）'));
    }
    return JoinOutcome.ok('已生成密钥，私钥保留在本机。', publicKey: key);
  }

  /// Redeems [code] against the node at [peerFile] and writes credentials into
  /// the new private [outputDir].
  Future<JoinOutcome> join({
    required String executable,
    required String code,
    required String peerFile,
    required String keyFile,
    required String outputDir,
    String? relayUrl,
    String? peerJson,
    bool lan = false,
  }) async {
    if (!isValidShortCode(code)) {
      return const JoinOutcome.failed('短码应为 8 位字母数字，如 ABCD-EFGH');
    }
    if (isMobile) {
      if ((peerJson?.trim().isEmpty ?? true) && peerFile.trim().isEmpty) {
        return const JoinOutcome.failed(
          '请粘贴节点的 EndpointAddr JSON 或提供应用私有节点地址文件',
        );
      }
      return _native('pairCode', {
        'code': normalizeShortCode(code),
        if (keyFile.trim().isNotEmpty) 'key_file': keyFile.trim(),
        if (peerFile.trim().isNotEmpty) 'peer_file': peerFile.trim(),
        if (peerJson?.trim().isNotEmpty ?? false) 'peer_json': peerJson!.trim(),
        if (outputDir.trim().isNotEmpty) 'output_dir': outputDir.trim(),
        if (relayUrl?.trim().isNotEmpty ?? false) 'relay': relayUrl!.trim(),
        'lan': lan,
      });
    }
    final cli = executable.trim().isEmpty
        ? defaultCetCliPath()
        : executable.trim();
    final bad =
        _absolute('CLI 路径', cli) ??
        _absolute('节点地址文件', peerFile) ??
        _absolute('私钥文件', keyFile) ??
        _absolute('输出目录', outputDir);
    if (bad != null) return JoinOutcome.failed(bad);
    final relay = relayUrl?.trim() ?? '';
    final ProcessResult result;
    try {
      result = await _run(cli, [
        'pair',
        '--code',
        normalizeShortCode(code),
        '--peer',
        peerFile.trim(),
        '--key',
        keyFile.trim(),
        '--output',
        outputDir.trim(),
        if (relay.isNotEmpty) ...['--relay-url', relay],
        if (lan) '--lan',
      ]).timeout(deadline);
    } on TimeoutException {
      return const JoinOutcome.failed('配对超时：节点不可达，短码未必已被消耗，可稍后重试');
    } on Object {
      return const JoinOutcome.failed('无法启动 cet，请检查 CLI 路径');
    }
    if (result.exitCode != 0) {
      return JoinOutcome.failed(_reason(result, '配对失败'));
    }
    return JoinOutcome.ok(
      '配对成功，凭据已保存到输出目录。',
      connectionsPath: _join(outputDir.trim(), 'connections.json'),
    );
  }

  /// Surfaces the CLI's own diagnosis, bounded and single-line, so the UI can
  /// never be flooded or used to echo credentials back.
  static String _reason(ProcessResult result, String fallback) {
    final text = '${result.stderr}'.trim().split('\n').first.trim();
    if (text.isEmpty) return fallback;
    return text.length > 200 ? '${text.substring(0, 200)}…' : text;
  }
}
