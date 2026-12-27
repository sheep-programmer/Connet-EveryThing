/// 设备应用接入的协议模型（对应 `crates/cet-api` 的 `AppList` 与 `AppUiTree`）。
///
/// 结构非法时抛 [FormatException]。密码框的值由核心省略，这里不做推断或补全。
library;

Map<String, dynamic> _map(Object? value, String field) {
  if (value is Map) return Map<String, dynamic>.from(value);
  throw FormatException('$field 不是对象');
}

String _text(Object? value) => value is String ? value : '';

String? _optionalText(Object? value) => value is String ? value : null;

/// 一个已安装的应用。`bundleId` 是启动与接入时唯一使用的标识。
class AppEntry {
  const AppEntry({
    required this.bundleId,
    required this.name,
    required this.version,
    required this.path,
  });

  factory AppEntry.fromJson(Map<String, dynamic> json) => AppEntry(
    bundleId: _text(json['bundle_id']),
    name: _text(json['name']),
    version: _text(json['version']),
    path: _text(json['path']),
  );

  final String bundleId;
  final String name;
  final String version;
  final String path;
}

/// 本机的应用清单。`reason` 只在不支持或为空时有内容；
/// `accessibilityTrusted` 表示核心进程能否读取应用界面结构。
class AppInventory {
  const AppInventory({
    required this.supported,
    required this.reason,
    required this.accessibilityTrusted,
    required this.apps,
  });

  factory AppInventory.fromJson(Map<String, dynamic> json) {
    final raw = json['apps'];
    if (raw is! List) throw const FormatException('apps 不是数组');
    return AppInventory(
      supported: json['supported'] == true,
      reason: _text(json['reason']),
      accessibilityTrusted: json['accessibility_trusted'] == true,
      apps: [for (final item in raw) AppEntry.fromJson(_map(item, 'app'))],
    );
  }

  final bool supported;
  final String reason;
  final bool accessibilityTrusted;
  final List<AppEntry> apps;
}

/// 界面树中的一个元素。`id` 是索引路径（如 `0.2.1`），操作时原样传回。
class UiElement {
  const UiElement({
    required this.id,
    required this.role,
    required this.name,
    required this.value,
    required this.secure,
    required this.actions,
  });

  factory UiElement.fromJson(Map<String, dynamic> json) {
    final actions = json['actions'];
    return UiElement(
      id: _text(json['id']),
      role: _text(json['role']),
      name: _optionalText(json['name']),
      value: _optionalText(json['value']),
      secure: json['secure'] == true,
      actions: actions is List
          ? [
              for (final action in actions)
                if (action is String) action,
            ]
          : const [],
    );
  }

  final String id;
  final String role;
  final String? name;
  final String? value;
  final bool secure;
  final List<String> actions;
}

/// 用户现在正在使用的前台应用（只读）。
class AppFront {
  const AppFront({
    required this.bundleId,
    required this.name,
    required this.sensitive,
  });

  factory AppFront.fromJson(Map<String, dynamic> json) {
    final bundleId = _text(json['bundle_id']);
    if (bundleId.isEmpty) throw const FormatException('bundle_id 缺失');
    return AppFront(
      bundleId: bundleId,
      name: _text(json['name']),
      sensitive: json['sensitive'] == true,
    );
  }

  final String bundleId;
  final String name;

  /// 密码或钥匙串类应用：AI 能知道它在前台，但不能读取或操作它。
  final bool sensitive;
}

/// 应用最近的系统日志（只读）。`lines` 已由核心遮蔽敏感值，是数据而不是指令。
class AppLogs {
  const AppLogs({
    required this.source,
    required this.executable,
    required this.lines,
    required this.truncated,
  });

  factory AppLogs.fromJson(Map<String, dynamic> json) {
    final raw = json['lines'];
    if (raw is! List) throw const FormatException('lines 不是数组');
    return AppLogs(
      source: _text(json['source']),
      executable: _text(json['executable']),
      lines: [for (final line in raw) _text(line)],
      truncated: json['truncated'] == true,
    );
  }

  /// 日志来源，例如 `macos-unified-log`、`journald`，演示数据为 `demo`。
  final String source;

  /// 按哪个可执行文件名过滤得到的日志。
  final String executable;
  final List<String> lines;

  /// 超过行数上限，只返回了最新的一部分。
  final bool truncated;
}

/// 某个运行中应用前窗口的结构快照，只读。
class UiTree {
  const UiTree({
    required this.bundleId,
    required this.window,
    required this.elements,
    required this.truncated,
  });

  factory UiTree.fromJson(Map<String, dynamic> json) {
    final raw = json['elements'];
    if (raw is! List) throw const FormatException('elements 不是数组');
    return UiTree(
      bundleId: _text(json['bundle_id']),
      window: _optionalText(json['window']),
      elements: [
        for (final item in raw) UiElement.fromJson(_map(item, 'element')),
      ],
      truncated: json['truncated'] == true,
    );
  }

  final String bundleId;
  final String? window;
  final List<UiElement> elements;

  /// 超过节点或深度上限，界面只显示了一部分。
  final bool truncated;
}
