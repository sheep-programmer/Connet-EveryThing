import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Shared by Dart and the Android/iOS/macOS host implementations.
const String platformHostChannelName = 'dev.cet.cet_app/host';

enum PlatformHostState {
  stopped,
  starting,
  running,
  stopping,
  blocked,
  unsupported,
  failed,
  unknown,
}

extension PlatformHostStateWire on PlatformHostState {
  String get wireName => switch (this) {
    PlatformHostState.stopped => 'stopped',
    PlatformHostState.starting => 'starting',
    PlatformHostState.running => 'running',
    PlatformHostState.stopping => 'stopping',
    PlatformHostState.blocked => 'blocked',
    PlatformHostState.unsupported => 'unsupported',
    PlatformHostState.failed => 'failed',
    PlatformHostState.unknown => 'unknown',
  };

  static PlatformHostState fromWire(Object? value) => switch (value) {
    'stopped' => PlatformHostState.stopped,
    'starting' => PlatformHostState.starting,
    'running' => PlatformHostState.running,
    'stopping' => PlatformHostState.stopping,
    'blocked' => PlatformHostState.blocked,
    'unsupported' => PlatformHostState.unsupported,
    'failed' => PlatformHostState.failed,
    _ => PlatformHostState.unknown,
  };
}

/// A capability is split into implementation support and user authorization.
/// A supported capability is still unavailable when [authorized] is false.
class PlatformCapability {
  const PlatformCapability({
    required this.name,
    required this.supported,
    required this.authorized,
    this.reasonCode,
    this.message,
  });

  final String name;
  final bool supported;
  final bool authorized;
  final String? reasonCode;
  final String? message;

  bool get usable => supported && authorized;

  factory PlatformCapability.fromMap(String name, Object? raw) {
    final map = _stringKeyedMap(raw);
    return PlatformCapability(
      name: name,
      supported: map['supported'] == true,
      authorized: map['authorized'] == true,
      reasonCode: _nullableString(map['reasonCode']),
      message: _nullableString(map['message']),
    );
  }

  Map<String, Object?> toMap() => <String, Object?>{
    'supported': supported,
    'authorized': authorized,
    if (reasonCode != null) 'reasonCode': reasonCode,
    if (message != null) 'message': message,
  };
}

/// Wire-compatible status returned by all platform host implementations.
class PlatformHostStatus {
  const PlatformHostStatus({
    required this.platform,
    required this.state,
    required this.supported,
    required this.canStart,
    required this.canStop,
    required this.capabilities,
    this.errorCode,
    this.message,
    this.constraints = const <String>[],
    this.details = const <String, Object?>{},
  });

  final String platform;
  final PlatformHostState state;
  final bool supported;
  final bool canStart;
  final bool canStop;
  final Map<String, PlatformCapability> capabilities;
  final String? errorCode;
  final String? message;
  final List<String> constraints;
  final Map<String, Object?> details;

  bool get isRunning => state == PlatformHostState.running;
  bool get isUnsupported => state == PlatformHostState.unsupported;

  factory PlatformHostStatus.fromMessage(Object? raw) {
    if (raw is! Map) {
      return PlatformHostStatus.failed(
        platform: 'unknown',
        errorCode: 'invalid_platform_status',
        message: '平台宿主返回了无法识别的状态',
      );
    }

    final map = _stringKeyedMap(raw);
    final capabilityMap = _stringKeyedMap(map['capabilities']);
    final capabilities = <String, PlatformCapability>{
      for (final entry in capabilityMap.entries)
        entry.key: PlatformCapability.fromMap(entry.key, entry.value),
    };
    final rawConstraints = map['constraints'];
    final constraints = rawConstraints is List
        ? rawConstraints.whereType<String>().toList(growable: false)
        : const <String>[];

    return PlatformHostStatus(
      platform: _string(map['platform'], fallback: 'unknown'),
      state: PlatformHostStateWire.fromWire(map['state']),
      supported: map['supported'] == true,
      canStart: map['canStart'] == true,
      canStop: map['canStop'] == true,
      capabilities: Map.unmodifiable(capabilities),
      errorCode: _nullableString(map['errorCode']),
      message: _nullableString(map['message']),
      constraints: List.unmodifiable(constraints),
      details: Map.unmodifiable(_stringKeyedMap(map['details'])),
    );
  }

  factory PlatformHostStatus.unsupported({
    required String platform,
    required String reasonCode,
    required String message,
    Map<String, Object?> details = const <String, Object?>{},
  }) => PlatformHostStatus(
    platform: platform,
    state: PlatformHostState.unsupported,
    supported: false,
    canStart: false,
    canStop: false,
    errorCode: reasonCode,
    message: message,
    details: details,
    capabilities: <String, PlatformCapability>{
      'lifecycle': PlatformCapability(
        name: 'lifecycle',
        supported: false,
        authorized: false,
        reasonCode: reasonCode,
        message: message,
      ),
    },
  );

  factory PlatformHostStatus.failed({
    required String platform,
    required String errorCode,
    required String message,
    Map<String, Object?> details = const <String, Object?>{},
  }) => PlatformHostStatus(
    platform: platform,
    state: PlatformHostState.failed,
    supported: true,
    canStart: false,
    canStop: false,
    errorCode: errorCode,
    message: message,
    details: details,
    capabilities: const <String, PlatformCapability>{},
  );

  Map<String, Object?> toMap() => <String, Object?>{
    'platform': platform,
    'state': state.wireName,
    'supported': supported,
    'canStart': canStart,
    'canStop': canStop,
    'capabilities': <String, Object?>{
      for (final entry in capabilities.entries) entry.key: entry.value.toMap(),
    },
    if (errorCode != null) 'errorCode': errorCode,
    if (message != null) 'message': message,
    if (constraints.isNotEmpty) 'constraints': constraints,
    if (details.isNotEmpty) 'details': details,
  };
}

/// Lifecycle entry point for the native Rust/QUIC host.
abstract interface class PlatformHost {
  Future<PlatformHostStatus> start({
    Map<String, Object?> options = const <String, Object?>{},
  });

  Future<PlatformHostStatus> stop();

  Future<PlatformHostStatus> status();

  /// Ask the OS for the permissions the host needs (Android: notifications, which
  /// a foreground service requires from Android 13). The user's answer arrives
  /// later, so poll [status] afterwards. macOS accepts an explicit
  /// `screenRecording` or `accessibility` permission selected by a user click.
  Future<PlatformHostStatus> requestPermissions({String? permission});

  /// Reserved for native network binding. Implementations must fail closed
  /// until the platform has a real, authorized binding implementation.
  Future<PlatformHostStatus> bindNetwork({
    Map<String, Object?> options = const <String, Object?>{},
  });
}

class MethodChannelPlatformHost implements PlatformHost {
  MethodChannelPlatformHost({required this.platform, MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(platformHostChannelName);

  final String platform;
  final MethodChannel _channel;

  @override
  Future<PlatformHostStatus> start({
    Map<String, Object?> options = const <String, Object?>{},
  }) => _invoke('start', options);

  @override
  Future<PlatformHostStatus> stop() => _invoke('stop');

  @override
  Future<PlatformHostStatus> status() => _invoke('status');

  @override
  Future<PlatformHostStatus> requestPermissions({String? permission}) =>
      _invoke(
        'requestPermissions',
        permission == null ? null : {'permission': permission},
      );

  @override
  Future<PlatformHostStatus> bindNetwork({
    Map<String, Object?> options = const <String, Object?>{},
  }) => _invoke('bindNetwork', options);

  Future<PlatformHostStatus> _invoke(
    String method, [
    Map<String, Object?>? arguments,
  ]) async {
    try {
      final raw = await _channel.invokeMethod<Object?>(method, arguments);
      return PlatformHostStatus.fromMessage(raw);
    } on MissingPluginException {
      return PlatformHostStatus.unsupported(
        platform: platform,
        reasonCode: 'method_channel_unavailable',
        message: '当前平台没有注册 CET 宿主通道',
      );
    } on PlatformException catch (error) {
      return PlatformHostStatus.failed(
        platform: platform,
        errorCode: error.code.isEmpty ? 'platform_channel_error' : error.code,
        message: error.message ?? '平台宿主调用失败',
        details: <String, Object?>{'method': method},
      );
    }
  }
}

class UnsupportedPlatformHost implements PlatformHost {
  const UnsupportedPlatformHost({
    required this.platform,
    this.reasonCode = 'unsupported_platform',
    this.message = '当前平台没有 CET Rust/QUIC 宿主实现',
  });

  final String platform;
  final String reasonCode;
  final String message;

  PlatformHostStatus get _status => PlatformHostStatus.unsupported(
    platform: platform,
    reasonCode: reasonCode,
    message: message,
  );

  @override
  Future<PlatformHostStatus> start({
    Map<String, Object?> options = const <String, Object?>{},
  }) async => _status;

  @override
  Future<PlatformHostStatus> stop() async => _status;

  @override
  Future<PlatformHostStatus> status() async => _status;

  @override
  Future<PlatformHostStatus> requestPermissions({String? permission}) async =>
      _status;

  @override
  Future<PlatformHostStatus> bindNetwork({
    Map<String, Object?> options = const <String, Object?>{},
  }) async => _status;
}

/// Selects the native channel on Android, iOS and macOS. Other platforms keep a
/// usable object so callers can render a structured unsupported state.
PlatformHost createPlatformHost({TargetPlatform? platform}) {
  if (kIsWeb) {
    return const UnsupportedPlatformHost(platform: 'web');
  }

  final target = platform ?? defaultTargetPlatform;
  return switch (target) {
    TargetPlatform.android => MethodChannelPlatformHost(platform: 'android'),
    TargetPlatform.iOS => MethodChannelPlatformHost(platform: 'ios'),
    TargetPlatform.macOS => MethodChannelPlatformHost(platform: 'macos'),
    _ => UnsupportedPlatformHost(platform: target.name),
  };
}

Map<String, Object?> _stringKeyedMap(Object? raw) {
  if (raw is! Map) return <String, Object?>{};
  return <String, Object?>{
    for (final entry in raw.entries)
      if (entry.key is String) entry.key as String: entry.value,
  };
}

String _string(Object? value, {required String fallback}) =>
    value is String && value.isNotEmpty ? value : fallback;

String? _nullableString(Object? value) => value is String ? value : null;
