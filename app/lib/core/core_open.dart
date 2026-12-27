// 按平台选择实现：有 dart:ffi 就加载 Rust 核心，否则（Web）给出明确的错误，由调用方回退到模拟。
export 'core_open_stub.dart' if (dart.library.ffi) 'core_open_ffi.dart';
