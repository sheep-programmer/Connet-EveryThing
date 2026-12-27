/// 高危目录判定的界面侧演示实现（真实判定在 Rust 的 cet-pod 中，见 docs/05 2.1 与 2.2）。
/// 这里只用于让「选择位置」的交互能给出即时、可理解的反馈。
class LocationCheckItem {
  const LocationCheckItem(this.ok, this.label, {this.hint});
  final bool ok;
  final String label;
  final String? hint;
}

class LocationCheck {
  const LocationCheck(this.items);
  final List<LocationCheckItem> items;
  bool get ok => items.every((i) => i.ok);
}

const _sensitive = <String>[
  '.ssh',
  '.gnupg',
  '.aws',
  '.azure',
  '.kube',
  '.docker',
  '.config',
  '.password-store',
  'library',
  'appdata',
  'keychains',
];

const _systemRoots = <String>[
  '/system',
  '/library',
  '/usr',
  '/bin',
  '/sbin',
  '/etc',
  '/var',
  '/private',
  '/applications',
  '/boot',
  '/dev',
  '/proc',
  '/sys',
  '/root',
  '/opt',
  'c:/windows',
  'c:/program files',
  'c:/programdata',
];

const _cloud = <String>[
  'icloud',
  'onedrive',
  'dropbox',
  'google drive',
  'googledrive',
  '坚果云',
  'nutstore',
  'mobile documents',
];

LocationCheck checkPodLocation(String raw) {
  final p = raw.trim().replaceAll('\\', '/');
  final lower = p.toLowerCase();
  if (p.isEmpty) {
    return const LocationCheck([LocationCheckItem(false, '请选择一个位置')]);
  }

  final isRoot = p == '/' || RegExp(r'^[a-zA-Z]:/?$').hasMatch(p);
  final isHome =
      p == '~' ||
      p == '~/' ||
      RegExp(r'^/(users|home)/[^/]+/?$', caseSensitive: false).hasMatch(p) ||
      RegExp(r'^[a-zA-Z]:/users/[^/]+/?$', caseSensitive: false).hasMatch(p);
  final inSystem = _systemRoots.any(
    (r) => lower == r || lower.startsWith('$r/'),
  );
  final segs = lower.split('/').where((s) => s.isNotEmpty).toList();
  final touchesSensitive = segs.any(_sensitive.contains);
  final inCloud = _cloud.any(lower.contains);
  final hasDots = segs.contains('..');

  final items = <LocationCheckItem>[
    LocationCheckItem(!hasDots, '路径已规范化', hint: hasDots ? '不允许包含 ..' : null),
    LocationCheckItem(
      !isRoot,
      '不是磁盘根目录',
      hint: isRoot ? '不能选整个磁盘，请选一个父目录，Pod 会在其中新建专用文件夹' : null,
    ),
    LocationCheckItem(
      !isHome,
      '不是用户主目录本身',
      hint: isHome ? '不能直接选主目录；可以选主目录下的 CET-Pods' : null,
    ),
    LocationCheckItem(
      !inSystem,
      '不在系统目录内',
      hint: inSystem ? '系统与程序目录在内置黑名单中，且不可移除' : null,
    ),
    LocationCheckItem(
      !touchesSensitive,
      '不含凭据或隐私目录',
      hint: touchesSensitive
          ? '命中 .ssh / .aws / Library / AppData 等高危目录'
          : null,
    ),
    LocationCheckItem(
      !inCloud,
      '不在云同步目录内',
      hint: inCloud ? '会被同步外传，还可能损坏磁盘镜像' : null,
    ),
  ];
  return LocationCheck(items);
}
