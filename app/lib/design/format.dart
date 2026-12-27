import '../data/models.dart';

String fmtPct(double v, {int digits = 0}) => '${v.toStringAsFixed(digits)}%';

String fmtGb(double v) {
  if (v >= 100) return '${v.toStringAsFixed(0)} GB';
  if (v >= 10) return '${v.toStringAsFixed(1)} GB';
  return '${v.toStringAsFixed(1)} GB';
}

String fmtMbps(double v) =>
    v >= 100 ? '${v.toStringAsFixed(0)} Mbps' : '${v.toStringAsFixed(1)} Mbps';

String fmtDuration(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes.remainder(60);
  final s = d.inSeconds.remainder(60);
  if (d.inDays >= 1) return '${d.inDays} 天 ${d.inHours.remainder(24)} 小时';
  if (h > 0) return '$h 小时 $m 分';
  if (m > 0) return '$m 分 ${s.toString().padLeft(2, '0')} 秒';
  return '$s 秒';
}

String fmtClock(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
  final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  return h > 0 ? '$h:$m:$s' : '$m:$s';
}

String fmtAgo(DateTime t, {DateTime? now}) {
  final d = (now ?? DateTime.now()).difference(t);
  if (d.inSeconds < 45) return '刚刚';
  if (d.inMinutes < 60) return '${d.inMinutes} 分钟前';
  if (d.inHours < 24) return '${d.inHours} 小时前';
  return '${d.inDays} 天前';
}

String fmtAgoDuration(Duration d) {
  if (d.inMinutes < 60) return '${d.inMinutes} 分钟前';
  if (d.inHours < 24) return '${d.inHours} 小时前';
  return '${d.inDays} 天前';
}

String fmtHm(DateTime t) =>
    '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

/// 系统名加版本，但不重复：核心报告的版本串（如 `Windows 11 Pro`）通常已带系统名，
/// 没带（只有 `26.0.1`）或为空时才补上。
String osText(OsKind os, String version) {
  final label = osLabel(os);
  final v = version.trim();
  if (v.isEmpty) return label;
  return v.toLowerCase().contains(label.toLowerCase()) ? v : '$label $v';
}

String osLabel(OsKind os) => switch (os) {
  OsKind.windows => 'Windows',
  OsKind.macos => 'macOS',
  OsKind.linux => 'Linux',
  OsKind.android => 'Android',
  OsKind.ios => 'iOS',
  OsKind.ipados => 'iPadOS',
};

/// 中间省略的哈希或 ID：7f3c…e1a9
String ellipsizeMiddle(String s, {int head = 4, int tail = 4}) =>
    s.length <= head + tail + 1
    ? s
    : '${s.substring(0, head)}…${s.substring(s.length - tail)}';

/// 紧凑时长：`68d`、`1h42m`、`9m`、`30s`
String fmtShortDuration(Duration d) {
  if (d.inDays >= 1) {
    return '${d.inDays}d${d.inHours.remainder(24) > 0 ? '${d.inHours.remainder(24)}h' : ''}';
  }
  if (d.inHours >= 1) {
    return '${d.inHours}h${d.inMinutes.remainder(60) > 0 ? '${d.inMinutes.remainder(60)}m' : ''}';
  }
  if (d.inMinutes >= 1) return '${d.inMinutes}m';
  return '${d.inSeconds}s';
}
