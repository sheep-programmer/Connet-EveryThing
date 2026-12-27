import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:path/path.dart' as p;

import 'profiles.dart';

String checkedName(String name) {
  if (name.trim().isEmpty ||
      name == '.' ||
      name == '..' ||
      name.contains(RegExp(r'[/\\\x00-\x1f\x7f]')) ||
      p.windows.isAbsolute(name) ||
      name.contains(':') ||
      (Platform.isWindows &&
          (name.endsWith('.') ||
              name.endsWith(' ') ||
              RegExp(
                r'^(con|prn|aux|nul|com\d|lpt\d)(\.|$)',
                caseSensitive: false,
              ).hasMatch(name)))) {
    throw const FormatException('无效的文件名');
  }
  return name;
}

/// One gate for all the files in an operation, including paused streams.
class TransferControl {
  Completer<void>? _wait;
  bool _cancelled = false, _keep = false;
  bool get paused => _wait != null;
  bool get cancelled => _cancelled;
  bool get keeping => _keep;
  void pause() {
    if (!_cancelled) _wait ??= Completer<void>();
  }

  void resume() {
    final c = _wait;
    _wait = null;
    c?.complete();
  }

  void cancel({bool keep = false}) {
    if (_cancelled && keep) return;
    _keep = keep;
    _cancelled = true;
    resume();
  }

  void check() {
    if (_cancelled) throw StateError('已取消传输');
  }

  Future<void> ready() async {
    while (_wait != null) {
      await _wait!.future;
    }
    check();
  }
}

typedef DownloadOrigin = ({String host, String user, String fingerprint});
typedef RemoteStamp = ({int size, int? modified});

RemoteStamp stamp(SftpFileAttrs a) {
  if (!a.isFile || a.size == null || a.size! < 0) {
    throw StateError('仅支持已知大小的普通文件');
  }
  return (size: a.size!, modified: a.modifyTime);
}

class _DigestOutput implements Sink<Digest> {
  late final Digest value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

/// A partial belongs to one verified SSH endpoint and one signed-in user.
/// Only the private temporary directory contains data. No key material, host
/// details or remote path are written to a recovery manifest.
class DownloadTicket {
  DownloadTicket._(
    this.origin,
    this.remote,
    this.target,
    this.scratch,
    this.expected,
  );
  final DownloadOrigin origin;
  final String remote;
  final File target;
  final Directory scratch;
  final RemoteStamp expected;
  File get _file => File(p.join(scratch.path, 'data'));
  int _done = 0;
  int get done => _done;
  Digest? _digest;
  Timer? _expiry;
  bool _busy = false, _discarded = false;
  static final _waiting = <DownloadTicket>{};
  static final _running = <DownloadTicket, TransferControl>{};
  static Future<void> clearPending() async {
    for (final control in _running.values.toList()) {
      control.cancel();
    }
    await Future.wait([for (final task in _waiting.toList()) task.discard()]);
  }

  static List<DownloadTicket> pending(DownloadOrigin origin) => [
    for (final task in _waiting)
      if (task.origin == origin) task,
  ];

  static Future<DownloadTicket> create(
    SftpClient client,
    DownloadOrigin origin,
    String remote,
    Directory folder,
  ) async {
    if (origin.fingerprint.isEmpty ||
        origin.host.isEmpty ||
        !p.posix.isAbsolute(remote)) {
      throw StateError('请先验证服务器身份和远端路径');
    }
    final name = checkedName(p.posix.basename(remote));
    final target = File(p.join(await folder.resolveSymbolicLinks(), name));
    await _checkNew(target);
    final expected = stamp(await client.stat(remote, followLink: false));
    final scratch = await Directory.systemTemp.createTemp('cet-download-');
    return DownloadTicket._(origin, remote, target, scratch, expected);
  }

  static Future<void> _checkNew(File f) async {
    if (await FileSystemEntity.type(f.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw StateError('目标已存在，不会覆盖。请另选目录或处理同名文件');
    }
  }

  Future<void> discard() async {
    if (_busy) throw StateError('传输仍在进行');
    _discarded = true;
    _expiry?.cancel();
    _waiting.remove(this);
    if (await scratch.exists()) await scratch.delete(recursive: true);
  }

  void _retain() {
    _waiting.add(this);
    _expiry = Timer(const Duration(hours: 1), () {
      discard().ignore();
    });
  }

  Future<void> _checkPrefix(
    SftpFile input,
    TransferControl gate,
    Sink<List<int>> digest,
  ) async {
    if (await FileSystemEntity.type(_file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await _file.length() != _done) {
      throw StateError('本机断点不完整，请重新下载');
    }
    final saved = _DigestOutput();
    final verify = sha256.startChunkedConversion(saved);
    await for (final chunk in _file.openRead()) {
      await gate.ready();
      verify.add(chunk);
      digest.add(chunk);
    }
    verify.close();
    if (saved.value != _digest) throw StateError('断点内容已变化，请重新下载');
    // SFTP v3 timestamps have one-second precision. Also sample the first
    // and last 32 KiB of the prefix without fetching the entire prefix.
    final local = await _file.open();
    try {
      final length = _done.clamp(0, 32768);
      for (final offset in {0, _done - length}) {
        await gate.ready();
        await local.setPosition(offset);
        final bytes = await local.read(length);
        final remote = await input.readBytes(offset: offset, length: length);
        if (bytes.length != length ||
            remote.length != length ||
            sha256.convert(bytes) != sha256.convert(remote)) {
          throw StateError('远端内容已变化，请重新下载');
        }
      }
    } finally {
      await local.close();
    }
  }

  /// Publish using exclusive create. A regular rename would replace a file
  /// another process created while the network transfer was in progress.
  Future<void> _publish(TransferControl gate, Digest expectedDigest) async {
    if (!p.equals(
      await target.parent.resolveSymbolicLinks(),
      target.parent.path,
    )) {
      throw StateError('本机目标目录已变化');
    }
    await _checkNew(target);
    await target.create(exclusive: true);
    try {
      final saved = _DigestOutput();
      final digest = sha256.startChunkedConversion(saved);
      final f = await target.open(mode: FileMode.writeOnly);
      try {
        await for (final bytes in _file.openRead()) {
          await gate.ready();
          digest.add(bytes);
          await f.writeFrom(bytes);
        }
        digest.close();
        if (saved.value != expectedDigest) throw StateError('本机暂存内容校验失败');
        await f.flush();
        gate.check();
      } finally {
        await f.close();
      }
    } catch (_) {
      if (await target.exists()) await target.delete();
      rethrow;
    }
  }

  Future<Digest> run(
    Transfer tx,
    DownloadOrigin identity, {
    void Function()? publishing,
  }) async {
    if (_busy || _discarded || identity != origin) {
      throw StateError('断点已失效或服务器身份不匹配');
    }
    _busy = true;
    _expiry?.cancel();
    _waiting.remove(this);
    final gate = tx.control;
    _running[this] = gate;
    final saved = _DigestOutput();
    final digest = sha256.startChunkedConversion(saved);
    bool streamed = false, retain = false, published = false;
    try {
      await _checkNew(target);
      if (stamp(await tx.sftp.stat(remote, followLink: false)) != expected) {
        throw StateError('远端文件大小或修改时间已变化，请重新下载');
      }
      final fd = await tx.sftp.open(remote);
      try {
        if (stamp(await fd.stat()) != expected) throw StateError('远端文件已变化');
        if (_done > 0) await _checkPrefix(fd, gate, digest);
        await gate.ready();
        if (_done == 0) await _file.create(exclusive: true);
        final local = await _file.open(mode: FileMode.writeOnlyAppend);
        try {
          if (await local.length() != _done) throw StateError('断点不完整');
          streamed = true;
          tx.onProgress?.call(_done, expected.size);
          await for (final chunk in fd.read(
            offset: _done,
            length: expected.size - _done,
            maxPendingRequests: 16,
          )) {
            await gate.ready();
            if (_done + chunk.length > expected.size) {
              throw StateError('远端文件超出预期大小');
            }
            await local.writeFrom(chunk);
            digest.add(chunk);
            _done += chunk.length;
            tx.onProgress?.call(_done, expected.size);
          }
          await gate.ready();
          await local.flush();
        } finally {
          await local.close();
        }
        if (_done != expected.size ||
            stamp(await fd.stat()) != expected ||
            stamp(await tx.sftp.stat(remote, followLink: false)) != expected) {
          throw StateError('下载时源文件发生变化');
        }
      } finally {
        await fd.close();
      }
      digest.close();
      streamed = false;
      _digest = saved.value;
      gate.check();
      publishing?.call();
      await _publish(gate, saved.value);
      published = true;
      return saved.value;
    } catch (e) {
      final disconnected =
          tx.disconnected?.call() == true ||
          e is SocketException ||
          e is TimeoutException ||
          (e is SftpStatusError &&
              (e.code == SftpStatusCode.noConnection ||
                  e.code == SftpStatusCode.connectionLost));
      if (_done > 0 &&
          expected.modified != null &&
          (gate.keeping || (!gate.cancelled && disconnected))) {
        if (streamed) {
          digest.close();
          _digest = saved.value;
        }
        retain = _digest != null && _waiting.length < 8;
      }
      if (retain) throw StateError('已保留下载断点 · 重新连接同一账号后可继续，1 小时内有效');
      rethrow;
    } finally {
      _running.remove(this);
      _busy = false;
      if (retain) {
        _retain();
      } else {
        try {
          await discard();
        } on FileSystemException {
          if (!published) rethrow;
        }
      }
    }
  }
}

class Transfer {
  Transfer(
    this.sftp, {
    this.onProgress,
    this.disconnected,
    TransferControl? control,
  }) : control = control ?? TransferControl();
  final SftpClient sftp;
  final void Function(int done, int total)? onProgress;
  final bool Function()? disconnected;
  final TransferControl control;
  bool get cancelled => control.cancelled;
  set cancelled(bool value) {
    if (value) control.cancel();
  }

  void check() => control.check();

  Future<void> upload(File src, String folder, {String? name}) async {
    await control.ready();
    final dest = p.posix.join(
      folder,
      checkedName(name ?? p.basename(src.path)),
    );
    if (await FileSystemEntity.type(src.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw StateError('仅上传普通文件');
    }
    final before = await src.stat();
    final size = before.size;
    final out = await sftp.open(
      dest,
      mode:
          SftpFileOpenMode.write |
          SftpFileOpenMode.create |
          SftpFileOpenMode.exclusive,
    );
    var offset = 0;
    try {
      try {
        await for (final data in src.openRead(0, size)) {
          await control.ready();
          await out.writeBytes(Uint8List.fromList(data), offset: offset);
          offset += data.length;
          onProgress?.call(offset, size);
        }
        await control.ready();
        final after = await src.stat();
        if (size != offset ||
            after.size != size ||
            before.modified != after.modified ||
            (await out.stat()).size != size) {
          throw StateError('上传时文件发生变化');
        }
      } finally {
        await out.close();
      }
    } catch (_) {
      try {
        await sftp.remove(dest);
      } catch (_) {}
      rethrow;
    }
  }

  Future<void> download(
    String src,
    Directory dir, {
    RemoteStamp? expected,
  }) async {
    await control.ready();
    final file = File(p.join(dir.path, checkedName(p.posix.basename(src))));
    final info = stamp(await sftp.stat(src, followLink: false));
    if (expected != null && expected != info) throw StateError('下载清单中的文件已变化');
    await file.create(exclusive: true);
    try {
      final input = await sftp.open(src);
      try {
        if (stamp(await input.stat()) != info) throw StateError('文件发生变化');
        final output = await file.open(mode: FileMode.writeOnly);
        var count = 0;
        try {
          await for (final data in input.read(
            length: info.size,
            maxPendingRequests: 16,
          )) {
            await control.ready();
            if (count + data.length > info.size) throw StateError('文件超出预期大小');
            await output.writeFrom(data);
            count += data.length;
            onProgress?.call(count, info.size);
          }
          await control.ready();
          if (info.size != count || stamp(await input.stat()) != info) {
            throw StateError('下载时源文件发生变化');
          }
        } finally {
          await output.close();
        }
      } finally {
        await input.close();
      }
    } catch (_) {
      if (await file.exists()) await file.delete();
      rethrow;
    }
  }

  static const maxText = 512 * 1024;
  Future<String> readText(String file) async {
    final info = await sftp.stat(file, followLink: false);
    if (!info.isFile || (info.size ?? maxText + 1) > maxText) {
      throw StateError('仅支持 512 KB 以内的普通文本文件');
    }
    final fd = await sftp.open(file);
    try {
      final bytes = await fd.readBytes(length: info.size);
      if (bytes.contains(0)) throw StateError('该文件包含二进制数据');
      return utf8.decode(bytes);
    } finally {
      await fd.close();
    }
  }

  Future<void> saveText(String file, String original, String text) async {
    final bytes = utf8.encode(text);
    if (bytes.length > maxText) throw StateError('文件超过 512 KB');
    if (await readText(file) != original) throw StateError('文件已被其他人修改，请重新打开');
    final before = await sftp.stat(file, followLink: false);
    if (!before.isFile) throw StateError('只能编辑普通文件');
    final staged = p.posix.join(p.posix.dirname(file), '.cet-edit-${newId()}');
    final fd = await sftp.open(
      staged,
      mode:
          SftpFileOpenMode.create |
          SftpFileOpenMode.exclusive |
          SftpFileOpenMode.write,
    );
    try {
      try {
        await fd.setStat(SftpFileAttrs(mode: SftpFileMode.value(384)));
        await fd.writeBytes(bytes);
        final permissions = before.mode?.value;
        if (permissions != null) {
          await fd.setStat(
            SftpFileAttrs(mode: SftpFileMode.value(permissions & 511)),
          );
        }
      } finally {
        await fd.close();
      }
      if (await readText(file) != original) {
        throw StateError('保存期间文件发生变化，请重新打开');
      }
      await sftp.rename(staged, file);
    } catch (_) {
      try {
        await sftp.remove(staged);
      } catch (_) {}
      rethrow;
    }
  }
}

void clearDownloadCache() => DownloadTicket.clearPending().ignore();
