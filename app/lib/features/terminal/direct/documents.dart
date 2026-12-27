import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'profiles.dart';
import 'sftp_io.dart';

bool get mobileDocuments => Platform.isIOS || Platform.isAndroid;
bool get canUseAgent => Platform.isLinux || Platform.isMacOS;
const _documents = MethodChannel('dev.cet.cet_app/documents');

Directory transferDirectory() {
  final folder = Directory(
    Platform.isIOS
        ? p.join(homePath(), 'Documents', 'CET')
        : p.join(homePath(), 'cet', 'transfers'),
  );
  return folder..createSync(recursive: true);
}

Future<({String name, String text})?> pickDocument(int limit) async {
  final data = await _documents.invokeMapMethod<String, dynamic>('pick', {
    'limit': limit,
  });
  if (data == null) return null;
  final bytes = data['bytes'] as Uint8List;
  if (bytes.length > limit) throw const FormatException('文件过大');
  return (name: p.basename(data['name'] as String), text: utf8.decode(bytes));
}

Future<String?> pickIdentity(Book book) async {
  final picked = await pickDocument(1024 * 1024);
  if (picked == null) return null;
  SSHKeyPair.isEncryptedPem(picked.text);
  final key = File(p.join(book.dir.path, 'identities', 'key-${newId()}'));
  Book.storePrivate(key, picked.text);
  var name = picked.name;
  for (var i = 2; book.keyFiles.containsKey(name); i++) {
    name = '${picked.name} ($i)';
  }
  book.keyFiles[name] = key.path;
  try {
    book.save();
  } catch (_) {
    book.keyFiles.remove(name);
    key.deleteSync();
    rethrow;
  }
  return key.path;
}

Future<bool> exportDocument(File file) async {
  final root = await transferDirectory().resolveSymbolicLinks();
  final path = await file.resolveSymbolicLinks();
  if (!p.isWithin(root, path)) throw StateError('只能导出下载目录内的文件');
  return await _documents.invokeMethod<bool>('export', {'path': path}) ?? false;
}

/// Keep potentially large binary data off the platform channel. The provider's
/// display name only becomes a remote basename after validation.
Future<void> withUploadDocument(
  Future<void> Function(File, String) send,
) async {
  // Android may direct Dart's systemTemp to code_cache. The picker pins
  // cacheDir, so ask it for the exact same root before creating the stage.
  final root = Platform.isAndroid
      ? Directory(
          await _documents.invokeMethod<String>('uploadCache') ??
              (throw StateError('系统缓存目录不可用')),
        )
      : Directory.systemTemp;
  final dir = await root.createTemp('cet-stage-');
  try {
    final source = File(p.join(dir.path, 'source'));
    final name = await _documents.invokeMethod<String>('pickUpload', {
      'path': source.path,
    });
    if (name == null) return;
    final checked = checkedName(name);
    if (await FileSystemEntity.type(source.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await source.length() > 256 * 1024 * 1024) {
      throw const FormatException('仅支持 256 MB 以内的普通文件');
    }
    await send(source, checked);
  } finally {
    await dir.delete(recursive: true);
  }
}
