import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:path/path.dart' as p;

import 'sftp_io.dart';

typedef BundleEntry = ({String path, Uint8List? bytes});
const bundleLimit = 32 * 1024 * 1024;
const _archiveLimit = bundleLimit + 4 * 1024 * 1024;
const _maxEntries = 1024;
void _require(bool ok, [String reason = '文件格式无效或不支持此归档选项']) {
  if (!ok) throw FormatException(reason);
}

String _name(String path) {
  final parts = path.split('/');
  _require(parts.length <= 24 && utf8.encode(path).length <= 512);
  for (final part in parts) {
    checkedName(part);
    _require(
      !part.endsWith(' ') &&
          !part.endsWith('.') &&
          !RegExp(
            r'^(con|prn|aux|nul|com\d|lpt\d)(\.|$)',
            caseSensitive: false,
          ).hasMatch(part),
      '文件名不适合跨平台解包',
    );
  }
  return path;
}

void _check(List<BundleEntry> files) {
  _require(files.isNotEmpty && files.length <= _maxEntries, '请选 1 到 1024 项');
  final keys = <String, bool>{};
  int total = 0;
  for (final e in files) {
    final name = _name(e.path).toLowerCase();
    _require(!keys.containsKey(name), '目录中有同名项');
    keys[name] = e.bytes != null;
    total += e.bytes?.length ?? 0;
    _require(total <= bundleLimit, '解压后最多 32 MiB');
  }
  for (final name in keys.keys) {
    var parent = p.posix.dirname(name);
    while (parent != '.') {
      _require(keys[parent] != true, '文件与目录重名');
      parent = p.posix.dirname(parent);
    }
  }
}

final _crcTable = List.generate(256, (n) {
  for (int i = 0; i < 8; i++) {
    n = n.isOdd ? (n >> 1) ^ 0xedb88320 : n >> 1;
  }
  return n;
});
int _crc(List<int> data) {
  int c = 0xffffffff;
  for (final b in data) {
    c = (c >> 8) ^ _crcTable[(c ^ b) & 255];
  }
  return c ^ 0xffffffff;
}

Uint8List _le(int n, [int width = 4]) =>
    Uint8List.fromList([for (int i = 0; i < width; i++) (n >> (8 * i)) & 255]);
int _get(Uint8List data, int at, [int width = 4]) {
  _require(at >= 0 && at + width <= data.length);
  int n = 0;
  for (int i = width - 1; i >= 0; i--) {
    n = (n << 8) | data[at + i];
  }
  return n;
}

Uint8List packFiles(List<BundleEntry> files, {required bool zip}) {
  _check(files);
  final out = BytesBuilder(copy: false), index = BytesBuilder(copy: false);
  final now = DateTime.now();
  for (final f in files) {
    final dir = f.bytes == null;
    final bytes = f.bytes ?? Uint8List(0);
    final name = utf8.encode(f.path + (dir ? '/' : ''));
    if (zip) {
      final offset = out.length;
      final coded = dir ? bytes : ZLibEncoder(raw: true).convert(bytes);
      final compress = coded.length < bytes.length;
      final payload = compress ? coded : bytes;
      final time = (now.hour << 11) | (now.minute << 5) | (now.second ~/ 2);
      final day = ((now.year - 1980) << 9) | (now.month << 5) | now.day;
      final fields = [
        ..._le(20, 2),
        ..._le(2048, 2),
        ..._le(compress ? 8 : 0, 2),
        ..._le(time, 2),
        ..._le(day, 2),
        ..._le(_crc(bytes)),
        ..._le(payload.length),
        ..._le(bytes.length),
        ..._le(name.length, 2),
        0,
        0,
      ];
      out
        ..add([80, 75, 3, 4, ...fields])
        ..add(name)
        ..add(payload);
      index
        ..add([
          80,
          75,
          1,
          2,
          20,
          0,
          ...fields,
          0,
          0,
          0,
          0,
          0,
          0,
          ..._le(dir ? 16 : 0),
          ..._le(offset),
        ])
        ..add(name);
    } else {
      final h = Uint8List(512);
      void field(int offset, int width, String s) {
        final bytes = utf8.encode(s);
        _require(bytes.length <= width, '文件名过长，请改用 ZIP');
        h.setRange(offset, offset + bytes.length, bytes);
      }

      void octal(int offset, int width, int n) =>
          field(offset, width, n.toRadixString(8).padLeft(width - 1, '0'));
      if (utf8.encode(f.path).length > 100) {
        field(345, 155, p.posix.dirname(f.path));
        field(0, 100, p.posix.basename(f.path));
      } else {
        field(0, 100, f.path);
      }
      octal(100, 8, dir ? 448 : 384);
      octal(108, 8, 0);
      octal(116, 8, 0);
      octal(124, 12, bytes.length);
      octal(136, 12, now.millisecondsSinceEpoch ~/ 1000);
      h.fillRange(148, 156, 32);
      h[156] = dir ? 53 : 48;
      field(257, 6, 'ustar');
      field(263, 2, '00');
      octal(148, 7, h.fold<int>(0, (a, b) => a + b));
      h[154] = 0;
      out
        ..add(h)
        ..add(bytes)
        ..add(Uint8List((-bytes.length) % 512));
    }
  }
  if (!zip) {
    out.add(Uint8List(1024));
    return Uint8List.fromList(gzip.encode(out.takeBytes()));
  }
  final offset = out.length;
  final size = index.length;
  out
    ..add(index.takeBytes())
    ..add([
      80,
      75,
      5,
      6,
      0,
      0,
      0,
      0,
      ..._le(files.length, 2),
      ..._le(files.length, 2),
      ..._le(size),
      ..._le(offset),
      0,
      0,
    ]);
  return out.takeBytes();
}

Future<Uint8List> _inflate(Uint8List data, int max, {bool raw = false}) async {
  final out = BytesBuilder(copy: false);
  final codec = raw ? ZLibDecoder(raw: true) : gzip.decoder;
  Stream<List<int>> chunks() async* {
    for (int i = 0; i < data.length; i += 4096) {
      yield Uint8List.sublistView(data, i, (i + 4096).clamp(0, data.length));
    }
  }

  await for (final bytes in chunks().transform(codec)) {
    _require(out.length + bytes.length <= max, '归档超过解压上限');
    out.add(bytes);
  }
  return out.takeBytes();
}

Future<List<BundleEntry>> unpackFiles(Uint8List data) async {
  _require(data.length <= _archiveLimit);
  final result = <BundleEntry>[];
  int total = 0;
  if (_get(data, 0, 2) == 0x4b50) {
    final end = data.length - 22;
    _require(_get(data, end) == 0x06054b50 && _get(data, end + 4) == 0);
    final n = _get(data, end + 10, 2);
    _require(n <= _maxEntries);
    int at = _get(data, end + 16);
    _require(at + _get(data, end + 12) == end);
    for (int i = 0; i < n; i++) {
      _require(_get(data, at) == 0x02014b50);
      final flags = _get(data, at + 8, 2), method = _get(data, at + 10, 2);
      _require(flags & 1 == 0 && (method == 0 || method == 8), '不支持加密或特殊压缩文件');
      final kind = (_get(data, at + 38) >> 16) & 0xf000;
      _require(kind == 0 || kind == 0x8000 || kind == 0x4000, '不展开链接与设备文件');
      final size = _get(data, at + 24),
          length = _get(data, at + 20),
          nl = _get(data, at + 28, 2);
      total += size;
      _require(total <= bundleLimit);
      final start = _get(data, at + 42);
      _require(
        _get(data, start) == 0x04034b50 && _get(data, start + 8, 2) == method,
      );
      final payload =
          start + 30 + _get(data, start + 26, 2) + _get(data, start + 28, 2);
      _require(payload + length <= _get(data, end + 16) && at + 46 + nl <= end);
      final path = utf8.decode(data.sublist(at + 46, at + 46 + nl));
      final dir = path.endsWith('/');
      _require(!dir || size == 0);
      final part = Uint8List.sublistView(data, payload, payload + length);
      final bytes = method == 0 ? part : await _inflate(part, size, raw: true);
      _require(
        bytes.length == size && _crc(bytes) == _get(data, at + 16),
        'ZIP 内容校验失败',
      );
      result.add((
        path: dir ? path.substring(0, path.length - 1) : path,
        bytes: dir ? null : bytes,
      ));
      at += 46 + nl + _get(data, at + 30, 2) + _get(data, at + 32, 2);
    }
    _require(at == end);
  } else {
    final plain = _get(data, 0, 2) == 0x8b1f
        ? await _inflate(data, _archiveLimit)
        : data;
    int i = 0;
    String field(int offset, int len) => utf8.decode(
      plain
          .sublist(i + offset, i + offset + len)
          .takeWhile((n) => n != 0)
          .toList(),
    );
    while (i + 512 <= plain.length) {
      if (plain[i] == 0) break;
      final expected = int.parse(field(148, 8).trim(), radix: 8);
      int sum = 0;
      for (int j = 0; j < 512; j++) {
        sum += j >= 148 && j < 156 ? 32 : plain[i + j];
      }
      _require(expected == sum, 'TAR 头部校验失败');
      final type = plain[i + 156];
      _require([0, 48, 53].contains(type), '仅支持普通文件和目录');
      final size = int.parse(field(124, 12).trim(), radix: 8);
      final prefix = field(345, 155);
      final path = (prefix.isEmpty ? '' : '$prefix/') + field(0, 100);
      final dir = type == 53;
      total += size;
      _require(
        size >= 0 &&
            total <= bundleLimit &&
            result.length < _maxEntries &&
            i + 512 + size <= plain.length &&
            (!dir || size == 0),
      );
      result.add((
        path: dir && path.endsWith('/')
            ? path.substring(0, path.length - 1)
            : path,
        bytes: dir
            ? null
            : Uint8List.sublistView(plain, i + 512, i + 512 + size),
      ));
      i += 512 + ((size + 511) ~/ 512) * 512;
    }
    _require(
      i + 512 <= plain.length && plain.skip(i).every((b) => b == 0),
      'TAR 结尾不完整',
    );
  }
  _check(result);
  return result;
}

class FolderJob {
  FolderJob(this.sftp, {this.progress});
  final SftpClient sftp;
  final void Function(int count, int bytes)? progress;
  final control = TransferControl();
  bool get cancelled => control.cancelled;
  set cancelled(bool value) {
    if (value) control.cancel();
  }

  void check() {
    if (cancelled) throw StateError('已取消');
  }

  Future<Uint8List> read(String path, int limit) async {
    check();
    final stat = await sftp.stat(path, followLink: false);
    _require(
      stat.isFile && stat.size != null && stat.size! <= limit,
      '仅支持 32 MiB 以内的普通文件',
    );
    final fd = await sftp.open(path);
    final buffer = BytesBuilder(copy: false);
    try {
      await for (final chunk in fd.read()) {
        check();
        _require(buffer.length + chunk.length <= limit);
        buffer.add(chunk);
      }
      _require(stat.size == buffer.length, '源文件已变化');
      return buffer.takeBytes();
    } finally {
      await fd.close();
    }
  }

  Future<List<BundleEntry>> collect(String root, Iterable<String> names) async {
    final files = <BundleEntry>[];
    int total = 0;
    Future<void> scan(String relative) async {
      check();
      _name(relative);
      _require(files.length < _maxEntries, '单次最多 1024 项');
      final path = p.posix.join(root, relative);
      final attr = await sftp.stat(path, followLink: false);
      if (attr.isDirectory) {
        files.add((path: relative, bytes: null));
        final rows = await sftp.listdir(path);
        for (final e in rows) {
          if (e.filename == '.' || e.filename == '..') continue;
          await scan('$relative/${checkedName(e.filename)}');
        }
      } else {
        final bytes = await read(path, bundleLimit - total);
        total += bytes.length;
        files.add((path: relative, bytes: bytes));
      }
      progress?.call(files.length, total);
    }

    for (final name in names) {
      await scan(checkedName(name));
    }
    _check(files);
    return files;
  }

  Future<void> archive(String root, Iterable<String> names, String name) async {
    final entries = await collect(root, names);
    final target = p.posix.join(root, checkedName(name));
    final zip = name.toLowerCase().endsWith('.zip');
    _require(
      zip || name.toLowerCase().endsWith('.tar.gz'),
      '请使用 .zip 或 .tar.gz',
    );
    final bytes = await Isolate.run(() => packFiles(entries, zip: zip));
    check();
    final fd = await sftp.open(
      target,
      mode:
          SftpFileOpenMode.create |
          SftpFileOpenMode.write |
          SftpFileOpenMode.exclusive,
    );
    try {
      try {
        for (int i = 0; i < bytes.length; i += 65536) {
          check();
          await fd.writeBytes(
            Uint8List.sublistView(bytes, i, (i + 65536).clamp(0, bytes.length)),
            offset: i,
          );
        }
        check();
      } finally {
        await fd.close();
      }
    } catch (_) {
      try {
        await sftp.remove(target);
      } catch (_) {}
      rethrow;
    }
  }

  // Plain directory transfers only keep the manifest and the current SFTP
  // window in memory. Archive extraction uses the separate decoder limits.
  static const maxBatchBytes = 16 * 1024 * 1024 * 1024;
  static const maxBatchEntries = 4096;
  int totalBytes = 0;
  int totalItems = 0;
  String current = '';
  Future<Directory> _stream(
    String root,
    Iterable<String> names,
    Directory dest,
  ) async {
    final manifest = <String, RemoteStamp?>{};
    final seen = <String>{};
    totalBytes = 0;
    Future<void> scan(String relative) async {
      await control.ready();
      _name(relative);
      _require(manifest.length < maxBatchEntries, '批量下载最多 4096 项');
      _require(seen.add(relative.toLowerCase()), '目录中有同名项');
      final remote = p.posix.join(root, relative);
      final info = await sftp.stat(remote, followLink: false);
      if (info.isDirectory) {
        manifest[relative] = null;
        for (final row in await sftp.listdir(remote)) {
          if (row.filename == '.' || row.filename == '..') continue;
          await scan('$relative/${checkedName(row.filename)}');
        }
      } else {
        final v = stamp(info);
        _require(v.size <= maxBatchBytes - totalBytes, '批量下载最多 16 GiB');
        totalBytes += v.size;
        manifest[relative] = v;
      }
    }

    for (final name in names) {
      await scan(checkedName(name));
    }
    _require(manifest.isNotEmpty, '请选择文件或目录');
    totalItems = manifest.length;
    await control.ready();
    final dir = await dest.createTemp('CET-');
    try {
      final resolvedRoot = await dir.resolveSymbolicLinks();
      var done = 0, bytes = 0;
      for (final item in manifest.entries) {
        await control.ready();
        current = item.key;
        progress?.call(done, bytes);
        final target = p.joinAll([dir.path, ...item.key.split('/')]);
        final source = p.posix.join(root, item.key);
        final attr = item.value;
        final folder = Directory(p.dirname(target));
        final parent = await folder.resolveSymbolicLinks();
        if (!p.isWithin(resolvedRoot, parent) &&
            !p.equals(resolvedRoot, parent)) {
          throw StateError('目标目录已变化');
        }
        if (attr == null) {
          _require(
            (await sftp.stat(source, followLink: false)).isDirectory,
            '远端目录已变化',
          );
          _require(
            await FileSystemEntity.type(target, followLinks: false) ==
                FileSystemEntityType.notFound,
            '目标目录已存在',
          );
          await Directory(target).create();
        } else {
          final tx = Transfer(
            sftp,
            control: control,
            onProgress: (n, _) => progress?.call(done, bytes + n),
          );
          await tx.download(source, folder, expected: attr);
          bytes += attr.size;
        }
        progress?.call(++done, bytes);
      }
      await control.ready();
      return dir;
    } catch (_) {
      await dir.delete(recursive: true);
      rethrow;
    }
  }

  Future<Directory> download(
    String root,
    Iterable<String> names,
    Directory dest, {
    bool extract = false,
  }) async {
    if (!extract) return _stream(root, names, dest);
    final entries = await _parse(
      await read(p.posix.join(root, checkedName(names.single)), _archiveLimit),
    );
    check();
    final dir = await dest.createTemp('CET-');
    try {
      for (final f in entries) {
        check();
        final target = p.joinAll([dir.path, ...f.path.split('/')]);
        if (f.bytes == null) {
          await Directory(target).create(recursive: true);
        } else {
          final file = File(target);
          await file.parent.create(recursive: true);
          await file.create(exclusive: true);
          await file.writeAsBytes(f.bytes!, flush: true);
        }
      }
      check();
      return dir;
    } catch (_) {
      await dir.delete(recursive: true);
      rethrow;
    }
  }

  static Future<List<BundleEntry>> _parse(Uint8List b) =>
      Isolate.run(() => unpackFiles(b));
}
