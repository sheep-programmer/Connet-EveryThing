import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dartssh2/dartssh2.dart';
import 'package:path/path.dart' as p;
import 'package:pinenacl/ed25519.dart';

import 'profiles.dart';

Future<String> generateIdentity(
  Book book,
  String label,
  String passphrase,
) async {
  if (passphrase.length < 8) throw const FormatException('请至少输入 8 个字符作为私钥口令');
  if (label.isEmpty || book.keyFiles.containsKey(label)) {
    throw StateError('请输入新的密钥名称');
  }
  final material = await Isolate.run(() {
    final pair = SigningKey.generate();
    final key = OpenSSHEd25519KeyPair(
      pair.verifyKey.asTypedList,
      pair.asTypedList,
      'cet',
    );
    final pem = key.toPem(passphrase: passphrase);
    return (
      pem,
      '${key.type} ${base64.encode(key.toPublicKey().encode())} cet',
    );
  });
  final dir = Directory(p.join(book.dir.path, 'identities'));
  dir.createSync(recursive: true);
  final file = File(p.join(dir.path, 'id_ed25519-${newId()}'));
  Book.storePrivate(file, material.$1);
  Book.storePrivate(File('${file.path}.pub'), '${material.$2}\n');
  book.keyFiles[label] = file.path;
  book.save();
  return material.$2;
}
