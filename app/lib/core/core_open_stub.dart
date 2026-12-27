import 'cet_core.dart';

/// Web 等不支持 dart:ffi 的平台：没有 Rust 核心可加载。
Future<CetCore> openRustCore({
  String? libraryPath,
  int tickMs = 1000,
  String mode = 'local',
  String? dataDir,
}) => Future.error(UnsupportedError('当前平台不支持加载 Rust 核心（没有 dart:ffi）'));
