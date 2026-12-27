import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:csv/csv.dart';
import 'package:path/path.dart' as path;

import '../../../app/core_dir.dart';
import '../../../app/container_paths.dart';

enum Wire { ssh, telnet, serial }

enum Login { password, key, agent }

String newId() {
  final r = Random.secure();
  return base64Url.encode(List.generate(15, (_) => r.nextInt(256)));
}

String homePath() =>
    iosApplicationHomeDirectory ??
    androidApplicationFilesDirectory ??
    Platform.environment['HOME'] ??
    Platform.environment['USERPROFILE'] ??
    '';
String expandHome(String s) =>
    s.startsWith('~/') ? path.join(homePath(), s.substring(2)) : s;
int checkedPort(String s, {bool zero = false}) {
  final n = int.tryParse(s.trim());
  if (n == null || n < (zero ? 0 : 1) || n > 65535) {
    throw const FormatException('端口应为 1 到 65535');
  }
  return n;
}

String checkedHost(String s) {
  if (s.isEmpty ||
      s.length > 253 ||
      RegExp(r'[\s\x00-\x20\x7f/@\\#?,]').hasMatch(s)) {
    throw const FormatException('请填写有效的主机名或 IP');
  }
  return s;
}

class Host {
  Host({
    String? id,
    required this.label,
    required this.host,
    this.user = '',
    this.port = 22,
    this.group = '',
    this.tags = '',
    this.note = '',
    this.login = Login.password,
    this.keyPath = '',
    this.jumps = '',
    this.proxy = '',
    this.wire = Wire.ssh,
    this.baud = 115200,
  }) : id = id ?? newId();
  final String id, label, host, user, group, tags, note, keyPath, jumps, proxy;
  final Login login;
  final Wire wire;
  final int port, baud;
  String get address => wire == Wire.serial
      ? '$host · $baud'
      : '${user.isEmpty ? "" : "$user@"}${host.contains(":") ? "[$host]" : host}:$port';
  String get pin => '[${host.toLowerCase()}]:$port';
  String get name => label.isEmpty ? host : label;
  String get protocol => switch (wire) {
    Wire.ssh => 'SSH',
    Wire.serial => '串口',
    Wire.telnet => 'Telnet',
  };
  void validate() {
    if ([
      host,
      label,
      user,
      group,
      tags,
      keyPath,
      jumps,
      proxy,
    ].any((v) => v.length > 2048 || RegExp(r'[\x00-\x1f\x7f]').hasMatch(v))) {
      throw const FormatException('连接参数过长或含控制字符');
    }
    if (wire == Wire.serial) {
      if (host.isEmpty || baud < 50 || baud > 4000000) {
        throw const FormatException('请选择串口和波特率');
      }
      return;
    }
    checkedPort('$port');
    checkedHost(host);
    if (wire == Wire.ssh) {
      if (user.trim().isEmpty) throw const FormatException('请填写 SSH 用户名');
      if (login == Login.key && !path.isAbsolute(expandHome(keyPath))) {
        throw const FormatException('请选择私钥文件的绝对路径');
      }
      if (proxy.isNotEmpty) parseProxy(proxy);
      if (jumps.isNotEmpty) parseJumps(jumps, user);
    }
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'label': label,
    'host': host,
    'port': port,
    'user': user,
    'wire': wire.name,
    'login': login.name,
    'group': group,
    'tags': tags,
    'note': note,
    'keyPath': keyPath,
    'jumps': jumps,
    'proxy': proxy,
    'baud': baud,
  };
  factory Host.fromMap(Map m) => Host(
    id: m['id'],
    label: m['label'],
    host: m['host'],
    port: m['port'] ?? 22,
    user: m['user'] ?? '',
    wire: Wire.values.byName(m['wire'] ?? 'ssh'),
    login: Login.values.byName(m['login'] ?? 'password'),
    group: m['group'] ?? '',
    tags: m['tags'] ?? '',
    note: m['note'] ?? '',
    keyPath: currentContainerPath(m['keyPath'] ?? ''),
    jumps: m['jumps'] ?? '',
    proxy: m['proxy'] ?? '',
    baud: m['baud'] ?? 115200,
  );
}

Uri parseProxy(String s) {
  final u = Uri.parse(s);
  if (!['http', 'socks5'].contains(u.scheme) ||
      u.userInfo.isNotEmpty ||
      u.host.isEmpty ||
      u.hasQuery ||
      u.hasFragment ||
      u.path.isNotEmpty && u.path != '/') {
    throw const FormatException('代理需为 http://主机:端口 或 socks5://主机:端口，不能包含凭据');
  }
  checkedPort(u.port.toString());
  return u;
}

List<Host> parseJumps(String text, String user) {
  if (text.trim().isEmpty) return [];
  final items = text.split(',');
  if (items.length > 6) throw const FormatException('最多支持 6 级跳板');
  return items.map((s) {
    final u = Uri.parse('ssh://${s.trim()}');
    if (u.path.isNotEmpty ||
        u.hasQuery ||
        u.hasFragment ||
        u.userInfo.contains(':') ||
        u.userInfo.contains('%')) {
      throw const FormatException('跳板格式为 user@host:port，不能包含密码');
    }
    return Host(
      label: '',
      host: checkedHost(u.host),
      port: u.hasPort ? checkedPort(u.port.toString()) : 22,
      user: u.userInfo.isEmpty ? user : u.userInfo,
    );
  }).toList();
}

class Imported {
  final hosts = <Host>[];
  int skipped = 0;
  int duplicates = 0;
  int ignoredSecrets = 0;
}

Imported importHosts(String source, List<Host> existing) {
  if (source.length > 4 * 1024 * 1024) {
    throw const FormatException('导入内容超过 4 MB');
  }
  final result = Imported();
  final ids = {for (final h in existing) '${h.wire}:${h.address}'};
  void row(Map<String, String> m) {
    try {
      String field(String k) {
        final value = (m[k] ?? '').trim();
        final marker = '__netcatty_csv_${k}_v1__:';
        return value.startsWith(marker)
            ? Uri.decodeComponent(value.substring(marker.length))
            : value;
      }

      if (field('password').isNotEmpty || field('passphrase').isNotEmpty) {
        result.ignoredSecrets++;
      }
      final proto = field('protocol').toLowerCase();
      if (!['', 'ssh', 'telnet'].contains(proto)) throw const FormatException();
      final telnet = proto == 'telnet';
      final raw = field('hostname/ip').isNotEmpty
          ? field('hostname/ip')
          : field('host');
      final key = field('keypath');
      final proxy = field('proxy');
      final jumps = field('proxyjump');
      if (telnet && (proxy.isNotEmpty || jumps.isNotEmpty)) {
        throw const FormatException();
      }
      final h = Host(
        label: field('label'),
        host: raw,
        port: field('port').isEmpty
            ? (telnet ? 23 : 22)
            : checkedPort(field('port')),
        user: field('username'),
        wire: telnet ? Wire.telnet : Wire.ssh,
        login: key.isEmpty ? Login.password : Login.key,
        keyPath: key,
        group: field('groups'),
        tags: field('tags'),
        note: field('notes'),
        jumps: jumps,
        proxy: proxy == 'direct' ? '' : proxy,
      );
      if (h.user.isNotEmpty || telnet) {
        h.validate();
      } else {
        checkedHost(h.host);
        if (proxy.isNotEmpty && proxy != 'direct') parseProxy(proxy);
        parseJumps(jumps, '');
      }
      if (!ids.add('${h.wire}:${h.address}')) {
        result.duplicates++;
        return;
      }
      result.hosts.add(h);
    } on FormatException {
      result.skipped++;
    }
  }

  final text = source.replaceFirst(RegExp('^\uFEFF'), '').trim();
  if (text.startsWith('[') || text.startsWith('{')) {
    final data = jsonDecode(text);
    final list = data is List ? data : data['hosts'];
    if (list is! List) throw const FormatException('未发现 hosts 数组');
    for (final m in list.whereType<Map>()) {
      row({
        'label': '${m["label"] ?? m["name"] ?? ""}',
        'host': '${m["hostname"] ?? m["host"] ?? m["address"] ?? ""}',
        for (final k in [
          'username',
          'port',
          'protocol',
          'group',
          'tags',
          'notes',
          'keyPath',
          'proxyJump',
          'proxy',
        ])
          (k == 'group' ? 'groups' : k.toLowerCase()): m[k] is List
              ? (m[k] as List).join(',')
              : (m[k] ?? '').toString(),
      });
    }
  } else {
    final rows = csv.decode(text);
    if (rows.isEmpty) throw const FormatException('没有可导入的行');
    final header = rows.first
        .map((e) => e.toString().toLowerCase().trim())
        .toList();
    if (!header.contains('hostname/ip') && !header.contains('host')) {
      throw const FormatException('找不到 Netcatty CSV 的 Hostname/IP 列');
    }
    for (final cells in rows.skip(1)) {
      row({
        for (var i = 0; i < min(header.length, cells.length); i++)
          header[i]: cells[i].toString(),
      });
    }
  }
  if (result.hosts.length > 2000) {
    throw const FormatException('单次最多导入 2000 台主机');
  }
  return result;
}

class Book {
  Book(this.dir);
  factory Book.local() {
    final base = defaultCoreDataDir();
    if (base == null) throw StateError('无法打开本机数据目录');
    return Book(Directory(path.join(Directory(base).parent.path, 'terminal')));
  }
  final Directory dir;
  File get file => File(path.join(dir.path, 'library.json'));
  final hosts = <Host>[];
  final pins = <String, String>{};
  final snippets = <String, String>{};
  final keyFiles = <String, String>{};
  void load() {
    if (!file.existsSync()) return;
    final m = jsonDecode(file.readAsStringSync()) as Map;
    hosts.addAll((m['hosts'] as List).map((v) => Host.fromMap(v)));
    pins.addAll(Map<String, String>.from(m['pins']));
    snippets.addAll(Map<String, String>.from(m['snippets']));
    keyFiles.addAll(
      Map<String, String>.from(m['keyFiles'] ?? {})
          .map((k, v) => MapEntry(k, currentContainerPath(v))),
    );
  }

  void save() {
    storePrivate(
      file,
      jsonEncode({
        'hosts': hosts,
        'pins': pins,
        'snippets': snippets,
        'keyFiles': keyFiles,
      }),
    );
  }

  static void storePrivate(File f, String data) {
    f.parent.createSync(recursive: true);
    final temp = f.parent.createTempSync('.save-');
    try {
      final staged = File(path.join(temp.path, 'content'))
        ..writeAsStringSync(data, flush: true);
      if (!Platform.isWindows && !Platform.isAndroid && !Platform.isIOS) {
        if (Process.runSync('chmod', ['600', staged.path]).exitCode != 0) {
          throw const FileSystemException('无法设置文件权限');
        }
      }
      staged.renameSync(f.path);
    } finally {
      temp.deleteSync(recursive: true);
    }
  }
}
