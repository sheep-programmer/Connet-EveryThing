import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

import 'cet_core.dart';
import 'protocol.dart';

/// 加载 Rust 核心（`crates/cet-ffi` 编出的动态库）。
///
/// 查找顺序：
/// 1. 调用方给的 [libraryPath]；
/// 2. 环境变量 `CET_FFI_LIB`；
/// 3. 应用包内的标准位置；
/// 4. 开发时：从当前目录往上找 `target/debug|release/<库名>`。
Future<CetCore> openRustCore({
  String? libraryPath,
  int tickMs = 1000,
  String mode = 'local',
  String? dataDir,
}) async {
  final lib = _loadLibrary(libraryPath);
  return FfiCore._(lib, tickMs: tickMs, mode: mode, dataDir: dataDir);
}

String get _bundledName {
  if (Platform.isWindows) return 'cet_ffi.dll';
  if (Platform.isMacOS || Platform.isIOS) return 'libcet_ffi.dylib';
  return 'libcet_ffi.so'; // Linux、Android
}

/// 返回宿主应用中可能放置 Rust 核心的路径，供加载器和测试共用。
///
/// `DynamicLibrary.open` 对 Android 的 JNI 库和 iOS 的进程符号使用裸名/`process()`
/// 即可，但桌面发布包必须使用相对可执行文件的路径，否则从 Finder、开始菜单或
/// Linux desktop 文件启动时，工作目录并不可靠。
@visibleForTesting
List<String> rustCoreLibraryCandidates({String? executablePath}) {
  final name = _bundledName;
  final candidates = <String>[];

  void add(String value) {
    if (value.isNotEmpty && !candidates.contains(value)) candidates.add(value);
  }

  if (Platform.isMacOS) {
    final executable = File(executablePath ?? Platform.resolvedExecutable);
    // Flutter macOS: Contents/MacOS/<app> → Contents/Frameworks/<library>.
    add(executable.parent.parent.uri.resolve('Frameworks/$name').toFilePath());
  } else if (Platform.isLinux) {
    final executable = File(executablePath ?? Platform.resolvedExecutable);
    // Linux bundle: <bundle>/cet_app → <bundle>/lib/<library>.
    add(executable.parent.uri.resolve('lib/$name').toFilePath());
    add(executable.parent.uri.resolve(name).toFilePath());
  } else if (Platform.isWindows) {
    final executable = File(executablePath ?? Platform.resolvedExecutable);
    add(executable.parent.uri.resolve(name).toFilePath());
  }

  // Android extracts jniLibs into the native library search path. Windows,
  // Linux and macOS also accept the bare name when the loader has an rpath.
  add(name);
  return candidates;
}

DynamicLibrary _loadLibrary(String? explicit) {
  final errors = <String>[];

  DynamicLibrary? tryOpen(String path) {
    try {
      return DynamicLibrary.open(path);
    } catch (e) {
      errors.add('$path：$e');
      return null;
    }
  }

  if (explicit != null && explicit.trim().isNotEmpty) {
    final l = tryOpen(explicit.trim());
    if (l != null) return l;
    throw ArgumentError('无法加载 Rust 核心：${errors.join('; ')}');
  }

  final env = Platform.environment['CET_FFI_LIB'];
  if (env != null && env.isNotEmpty) {
    final l = tryOpen(env);
    if (l != null) return l;
  }

  // iOS 静态链接进可执行文件，符号就在进程里。
  if (Platform.isIOS) {
    try {
      final l = DynamicLibrary.process();
      l.lookup<NativeFunction<Uint32 Function()>>('cet_abi_version');
      return l;
    } catch (e) {
      errors.add('process()：$e');
    }
  }

  for (final candidate in rustCoreLibraryCandidates()) {
    final bundled = tryOpen(candidate);
    if (bundled != null) return bundled;
  }

  // 开发环境：仓库里 cargo 的输出目录
  var dir = Directory.current;
  for (var i = 0; i < 5; i++) {
    for (final profile in const ['release', 'debug']) {
      final f = File('${dir.path}/target/$profile/$_bundledName');
      if (f.existsSync()) {
        final l = tryOpen(f.path);
        if (l != null) return l;
      }
    }
    final parent = dir.parent;
    if (parent.path == dir.path) break;
    dir = parent;
  }

  throw StateError(
    '找不到 Rust 核心动态库（$_bundledName）。先运行 scripts/build-core.sh。\n${errors.join('\n')}',
  );
}

// ---------------------------------------------------------------- 原生签名

typedef _AbiVersionC = Uint32 Function();
typedef _AbiVersionD = int Function();
typedef _NewC = Pointer<Void> Function(Pointer<Utf8>);
typedef _NewD = Pointer<Void> Function(Pointer<Utf8>);
typedef _FreeC = Void Function(Pointer<Void>);
typedef _FreeD = void Function(Pointer<Void>);
typedef _StrFnC = Pointer<Utf8> Function(Pointer<Void>);
typedef _StrFnD = Pointer<Utf8> Function(Pointer<Void>);
typedef _DispatchC = Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>);
typedef _DispatchD = Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>);
typedef _StringFreeC = Void Function(Pointer<Utf8>);
typedef _StringFreeD = void Function(Pointer<Utf8>);

class FfiCore implements JsonCore {
  @override
  CoreAccess accessFor(String nodeId) => const CoreAccess('owner');
  @override
  List<CoreConnection> get connections => const [];
  FfiCore._(
    DynamicLibrary lib, {
    required int tickMs,
    required String mode,
    String? dataDir,
    Duration pollInterval = const Duration(milliseconds: 250),
  }) {
    try {
      final abi = lib.lookupFunction<_AbiVersionC, _AbiVersionD>(
        'cet_abi_version',
      )();
      if (abi != kAbiVersion) {
        throw StateError('Rust 核心的 ABI 版本是 v$abi，界面需要 v$kAbiVersion，请重新编译核心');
      }
      _coreNew = lib.lookupFunction<_NewC, _NewD>('cet_core_new');
      _coreFree = lib.lookupFunction<_FreeC, _FreeD>('cet_core_free');
      _info = lib.lookupFunction<_StrFnC, _StrFnD>('cet_core_info');
      _snapshot = lib.lookupFunction<_StrFnC, _StrFnD>('cet_core_snapshot');
      _poll = lib.lookupFunction<_StrFnC, _StrFnD>('cet_core_poll');
      _dispatch = lib.lookupFunction<_DispatchC, _DispatchD>(
        'cet_core_dispatch',
      );
      _query = lib.lookupFunction<_DispatchC, _DispatchD>('cet_core_query');
      _tick = lib.lookupFunction<_FreeC, _FreeD>('cet_core_tick');
      _stringFree = lib.lookupFunction<_StringFreeC, _StringFreeD>(
        'cet_string_free',
      );
      for (final name in [
        'cet_core_dispatch',
        'cet_core_query',
        'cet_core_snapshot',
        'cet_core_poll',
        'cet_string_free',
      ]) {
        _workerAddresses[name] = lib.lookup<Void>(name).address;
      }

      final cfg = jsonEncode({
        'tick_ms': tickMs,
        'mode': mode,
        'data_dir': ?dataDir,
      }).toNativeUtf8();
      try {
        _handle = _coreNew(cfg);
      } finally {
        malloc.free(cfg);
      }
      if (_handle == nullptr) {
        throw StateError('Rust 核心初始化失败${_lastError(lib)}');
      }

      final infoJson = _take(_info(_handle));
      _initialInfo = CoreInfo.fromJson(
        jsonDecode(infoJson) as Map<String, dynamic>,
      );
      if (info.protocolVersion != kProtocolVersion) {
        throw StateError(
          '协议版本不匹配：核心 v${info.protocolVersion}，界面 v$kProtocolVersion',
        );
      }
      if (info.abiVersion != kAbiVersion) {
        throw StateError(
          '核心信息中的 ABI 版本是 v${info.abiVersion}，界面需要 v$kAbiVersion',
        );
      }
      _timer = Timer.periodic(pollInterval, (_) => pump());
    } catch (_) {
      // Construction can fail after cet_core_new has returned a valid handle
      // (for example, with an incompatible info payload). Do not leak the
      // native runtime while reporting the startup error to Flutter.
      if (_handle != nullptr) {
        final handle = _handle;
        _handle = nullptr;
        _coreFree(handle);
      }
      rethrow;
    }
  }

  late final _NewD _coreNew;
  late final _FreeD _coreFree;
  late final _StrFnD _info;
  late final _StrFnD _snapshot;
  late final _StrFnD _poll;
  late final _DispatchD _dispatch;
  late final _DispatchD _query;
  late final _FreeD _tick;
  late final _StringFreeD _stringFree;

  Pointer<Void> _handle = nullptr;
  Timer? _timer;
  // sync：事件在 pump() 里同步分发，命令返回时界面状态已经更新
  final _events = StreamController<CoreEvent>.broadcast(sync: true);
  final _workerAddresses = <String, int>{};
  final _pendingNative = <Future<String>>{};
  Future<void>? _eventPoll;
  bool get _backgroundNative =>
      _initialInfo.isLive &&
      (Platform.isAndroid || Platform.isMacOS || Platform.isLinux);

  Future<String> _nativeInBackground(String name, [String? input]) async {
    if (_closed) throw StateError('核心已关闭');
    final args = (
      handle: _handle.address,
      function: _workerAddresses[name]!,
      free: _workerAddresses['cet_string_free']!,
      input: input,
    );
    // Capture only primitive addresses/text, never the core object or its Timer.
    final pending = Isolate.run(() => _invokeNativeJson(args));
    _pendingNative.add(pending);
    try {
      return await pending;
    } finally {
      _pendingNative.remove(pending);
    }
  }

  late final CoreInfo _initialInfo;
  @override
  CoreInfo get info {
    if (!_backgroundNative || _closed) {
      return _initialInfo;
    }
    try {
      return CoreInfo.fromJson(
        jsonDecode(_take(_info(_handle))) as Map<String, dynamic>,
      );
    } catch (_) {
      return _initialInfo;
    }
  }

  bool get _closed => _handle == nullptr;

  String _take(Pointer<Utf8> p) {
    if (p == nullptr) throw StateError('核心返回了空结果');
    try {
      return p.toDartString();
    } finally {
      _stringFree(p);
    }
  }

  @override
  Future<MeshSnapshot> snapshot() async {
    if (_closed) throw StateError('核心已关闭');
    final raw = _backgroundNative
        ? await _nativeInBackground('cet_core_snapshot')
        : _take(_snapshot(_handle));
    final json = jsonDecode(raw) as Map<String, dynamic>;
    return MeshSnapshot.fromJson(json);
  }

  @override
  Stream<CoreEvent> get events => _events.stream;

  @override
  Future<CmdResult> dispatch(Command command) async {
    if (_closed) return CmdResult.error('closed', '核心已关闭');
    if (_backgroundNative) {
      return _callJsonAsync('cet_core_dispatch', command.toJson());
    }
    final cmd = jsonEncode(command.toJson()).toNativeUtf8();
    try {
      return _decodeResult(_take(_dispatch(_handle, cmd)));
    } finally {
      malloc.free(cmd);
    }
  }

  /// 后端扩展入口；参数字段与 cet-api 的 Query/Command 保持一致。
  @override
  Future<CmdResult> query(Map<String, Object?> query) async => _backgroundNative
      ? _callJsonAsync('cet_core_query', query)
      : _callJson(_query, query);
  @override
  Future<CmdResult> dispatchJson(Map<String, Object?> command) async =>
      _backgroundNative
      ? _callJsonAsync('cet_core_dispatch', command)
      : _callJson(_dispatch, command);

  Future<CmdResult> _callJsonAsync(
    String name,
    Map<String, Object?> value,
  ) async {
    if (_closed) return CmdResult.error('closed', '核心已关闭');
    if (_pendingNative.length >= 16) {
      return CmdResult.error('busy', '核心请求过多，请稍后重试');
    }
    final payload = Map<String, Object?>.of(value)..remove('_node_id');
    try {
      final result = _decodeResult(
        await _nativeInBackground(name, jsonEncode(payload)),
      );
      if (name == 'cet_core_dispatch') {
        // A poll that began before the mutation may contain older state. Wait
        // for it, then drain once after this command before completing its API.
        await _eventPoll;
        if (!_closed) await _pumpInBackground();
      }
      return result;
    } catch (_) {
      return CmdResult.error('protocol', '核心调用未完成');
    }
  }

  CmdResult _callJson(_DispatchD invoke, Map<String, Object?> value) {
    if (_closed) return CmdResult.error('closed', '核心已关闭');
    // Routing metadata belongs to the client transport, not the native API.
    // Match the remote adapter when targeting this single embedded runtime.
    final payload = Map<String, Object?>.of(value)..remove('_node_id');
    final input = jsonEncode(payload).toNativeUtf8();
    try {
      return _decodeResult(_take(invoke(_handle, input)));
    } catch (_) {
      return CmdResult.error('protocol', '核心返回了无效响应');
    } finally {
      malloc.free(input);
    }
  }

  CmdResult _decodeResult(String raw) {
    try {
      final json = jsonDecode(raw);
      if (json is! Map) return CmdResult.error('protocol', '核心返回了无效响应');
      return CmdResult.fromJson(json.cast<String, dynamic>());
    } catch (_) {
      return CmdResult.error('protocol', '核心返回了无效响应');
    }
  }

  @override
  void pump() {
    if (_closed || _events.isClosed) return;
    if (_backgroundNative) {
      if (_eventPoll == null) unawaited(_pumpInBackground());
      return;
    }
    final List<dynamic> raw;
    try {
      raw = jsonDecode(_take(_poll(_handle))) as List<dynamic>;
    } catch (e) {
      debugPrint('读取核心事件失败：$e');
      return;
    }
    for (final item in raw) {
      try {
        final ev = CoreEvent.fromJson((item as Map).cast<String, dynamic>());
        if (ev != null) _events.add(ev);
      } catch (e) {
        // 一条坏事件不能拖垮整个事件流
        debugPrint('忽略无法解析的核心事件：$e');
      }
    }
  }

  Future<void> _pumpInBackground() => _eventPoll ??= _readEventsInBackground()
      .whenComplete(() => _eventPoll = null);

  Future<void> _readEventsInBackground() async {
    try {
      final raw =
          jsonDecode(await _nativeInBackground('cet_core_poll')) as List;
      if (_closed || _events.isClosed) return;
      for (final item in raw) {
        final event = CoreEvent.fromJson((item as Map).cast<String, dynamic>());
        if (event != null) _events.add(event);
      }
    } catch (error) {
      if (!_closed) debugPrint('读取核心事件失败：$error');
    }
  }

  /// 手动推进一次指标（仅在 tick_ms = 0 时有意义，测试用）。
  @visibleForTesting
  void tickForTest() {
    if (!_closed) _tick(_handle);
  }

  Future<void>? _disposing;

  @override
  Future<void> dispose() => _disposing ??= _disposeNative();

  Future<void> _disposeNative() async {
    _timer?.cancel();
    if (!_closed) {
      final h = _handle;
      _handle = nullptr;
      await Future.wait(
        _pendingNative.toList().map(
          (pending) => pending.then<void>((_) {}, onError: (Object _) {}),
        ),
      );
      _coreFree(h);
    }
    await _events.close();
  }
}

String _invokeNativeJson(
  ({int handle, int function, int free, String? input}) args,
) {
  final handle = Pointer<Void>.fromAddress(args.handle);
  Pointer<Utf8> result;
  if (args.input == null) {
    final invoke = Pointer<NativeFunction<_StrFnC>>.fromAddress(args.function)
        .asFunction<_StrFnD>();
    result = invoke(handle);
  } else {
    final input = args.input!.toNativeUtf8();
    try {
      final invoke = Pointer<NativeFunction<_DispatchC>>.fromAddress(
        args.function,
      ).asFunction<_DispatchD>();
      result = invoke(handle, input);
    } finally {
      malloc.free(input);
    }
  }
  if (result == nullptr) throw StateError('核心返回了空结果');
  try {
    return result.toDartString();
  } finally {
    Pointer<NativeFunction<_StringFreeC>>.fromAddress(args.free)
        .asFunction<_StringFreeD>()(result);
  }
}

/// The reason `cet_core_new` gave for failing, or '' for a library that predates
/// `cet_last_error`. Read immediately after the failing call.
String _lastError(DynamicLibrary lib) {
  try {
    final read = lib
        .lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
          'cet_last_error',
        );
    final free = lib
        .lookupFunction<
          Void Function(Pointer<Utf8>),
          void Function(Pointer<Utf8>)
        >('cet_string_free');
    final raw = read();
    if (raw == nullptr) return '';
    final message = raw.toDartString();
    free(raw);
    return '：$message';
  } on Object {
    return '';
  }
}

/// Keep the native image resident while its Rust directory capabilities exist.
class WorkspaceBridge {
  WorkspaceBridge({String? libraryPath})
    : _lib = _workspaceLibrary(libraryPath);
  static DynamicLibrary _workspaceLibrary(String? path) {
    final engine = _loadLibrary(path);
    if (engine.providesSymbol('cet_workspace_scope')) return engine;
    if ((path?.isNotEmpty ?? false) ||
        !(Platform.isWindows || Platform.isLinux)) {
      throw StateError('核心版本不支持目录授权');
    }
    final base = File(Platform.resolvedExecutable).absolute.parent.uri;
    final module = File.fromUri(
      base.resolve(
        Platform.isWindows ? 'cet_access.dll' : 'lib/libcet_access.so',
      ),
    );
    if (FileSystemEntity.typeSync(module.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw StateError('应用缺少目录授权组件，请更新安装包');
    }
    return DynamicLibrary.open(module.path);
  }

  final DynamicLibrary _lib;
  late final int _fn = _lib
      .lookup<NativeFunction<Pointer<Utf8> Function(Pointer<Utf8>)>>(
        'cet_workspace_scope',
      )
      .address;
  late final int _free = _lib
      .lookup<NativeFunction<_StringFreeC>>('cet_string_free')
      .address;

  Future<dynamic> call(Map<String, Object?> data) {
    final args = (_fn, _free, jsonEncode(data));
    return Isolate.run(() => _workspaceCall(args));
  }
}

dynamic _workspaceCall((int, int, String) args) {
  final fn =
      Pointer<
            NativeFunction<Pointer<Utf8> Function(Pointer<Utf8>)>
          >.fromAddress(args.$1)
          .asFunction<Pointer<Utf8> Function(Pointer<Utf8>)>();
  final release = Pointer<NativeFunction<_StringFreeC>>.fromAddress(args.$2)
      .asFunction<_StringFreeD>();
  final input = args.$3.toNativeUtf8();
  try {
    final p = fn(input);
    if (p == nullptr) throw StateError('目录服务没有返回结果');
    try {
      final value = jsonDecode(p.toDartString()) as Map;
      if (value['ok'] != true) throw StateError('文件不可访问、超出大小限制或已存在');
      return value['data'];
    } finally {
      release(p);
    }
  } finally {
    malloc.free(input);
  }
}
