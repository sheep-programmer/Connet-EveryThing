import 'core_dir.dart';

/// iOS keeps the data during an upgrade, but may change the container UUID.
/// Rebase only known CET files. Never rewrite arbitrary absolute paths.
String currentContainerPath(String value, {String? home}) {
  final current = home ?? iosApplicationHomeDirectory;
  if (current == null || !value.startsWith('/')) return value;
  final boundary = value.lastIndexOf('/Library/Application Support/');
  if (boundary < 0) return value;
  final previous = value.substring(0, boundary);
  final suffix = value.substring(boundary);
  const support = '/Library/Application Support/';
  if (!suffix.startsWith('${support}MeshClient/cet/client/') &&
      !suffix.startsWith('${support}cet/terminal/identities/')) {
    return value;
  }
  if (suffix.split('/').any((p) => p == '..' || p == '.')) return value;
  final uuid = RegExp(
    r'/Application/[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}$',
  );
  final a = uuid.firstMatch(previous);
  final b = uuid.firstMatch(current);
  if (a == null ||
      b == null ||
      previous.substring(0, a.start) != current.substring(0, b.start)) {
    return value;
  }
  return '$current$suffix';
}
