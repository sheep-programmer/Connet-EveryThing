import 'dart:convert';

import 'package:flutter/material.dart';

import '../ai/ai_client.dart';
import '../data/models.dart';
import 'settings_store_stub.dart' if (dart.library.io) 'settings_store_io.dart';

enum CursorShape { bar, block, underline }

/// 一份完整、可持久化的界面设置。
///
/// 文件里可能有 AI 服务密钥，所以存储实现必须只允许本人读写。所有字段都
/// 做了范围/枚举校验：损坏或来自旧版本的字段回退到默认值，不能让一份坏
/// 配置文件阻止应用启动。
class StoredSettings {
  const StoredSettings({
    this.themeMode = ThemeMode.dark,
    this.reduceMotion = false,
    this.sharePolicy = 'idleOnly',
    this.allowRemoteView = true,
    this.allowUnattended = false,
    this.meshOnlyBrowse = true,
    this.mcpProfile = 'agent',
    this.mcpMaxRisk = 2,
    this.yieldCpuPct = 25,
    this.terminalFontSize = 13,
    this.cursorShape = CursorShape.bar,
    this.cursorBlink = true,
    this.cursorLine = true,
    this.cursorWidth = 2,
    this.relayUrl = '',
    this.endpoint = '',
    this.model = '',
    this.protocol = AiProtocol.openaiChat,
    this.apiKey = '',
    this.bearerAuth = false,
  });

  final ThemeMode themeMode;
  final bool reduceMotion;
  final String sharePolicy;
  final bool allowRemoteView;
  final bool allowUnattended;
  final bool meshOnlyBrowse;
  final String mcpProfile;
  final int mcpMaxRisk;
  final double yieldCpuPct;
  final double terminalFontSize;
  final CursorShape cursorShape;
  final bool cursorBlink;
  final bool cursorLine;
  final int cursorWidth;
  final String relayUrl;

  final String endpoint;
  final String model;
  final AiProtocol protocol;
  final String apiKey;
  final bool bearerAuth;
}

/// 读写应用设置。网页版没有实现（返回 null，设置只留在内存里）。
abstract interface class AppSettingsStore {
  StoredSettings? load();
  void save(StoredSettings settings);
}

/// 原生客户端默认的存储位置；网页版为 null。
AppSettingsStore? defaultAppSettingsStore() => createAppSettingsStore();

/// 旧版只保存 AI 设置，字段与现在兼容；读取时缺失的字段使用默认值。
String encodeSettings(StoredSettings s) => jsonEncode({
  'themeMode': switch (s.themeMode) {
    ThemeMode.dark => 'dark',
    ThemeMode.light => 'light',
    ThemeMode.system => 'system',
  },
  'reduceMotion': s.reduceMotion,
  'sharePolicy': s.sharePolicy,
  'allowRemoteView': s.allowRemoteView,
  'allowUnattended': s.allowUnattended,
  'meshOnlyBrowse': s.meshOnlyBrowse,
  'mcpProfile': s.mcpProfile,
  'mcpMaxRisk': s.mcpMaxRisk,
  'yieldCpuPct': s.yieldCpuPct,
  'terminalFontSize': s.terminalFontSize,
  'cursorShape': s.cursorShape.name,
  'cursorBlink': s.cursorBlink,
  'cursorLine': s.cursorLine,
  'cursorWidth': s.cursorWidth,
  'relayUrl': s.relayUrl,
  'endpoint': s.endpoint,
  'model': s.model,
  'protocol': _protocolName(s.protocol),
  'apiKey': s.apiKey,
  'bearerAuth': s.bearerAuth,
});

/// 解析保存的设置。不是 JSON 对象时返回 null。
StoredSettings? decodeSettings(String text) {
  final Object? decoded;
  try {
    decoded = jsonDecode(text);
  } on FormatException {
    return null;
  }
  if (decoded is! Map) return null;
  final map = Map<String, dynamic>.from(decoded);
  String str(String key, [String fallback = '']) =>
      map[key] is String ? map[key] as String : fallback;
  bool flag(String key, bool fallback) =>
      map[key] is bool ? map[key] as bool : fallback;
  double number(String key, double fallback) => map[key] is num
      ? (map[key] as num).toDouble().clamp(0, double.infinity).toDouble()
      : fallback;

  return StoredSettings(
    themeMode: switch (str('themeMode')) {
      'light' => ThemeMode.light,
      'system' => ThemeMode.system,
      _ => ThemeMode.dark,
    },
    reduceMotion: flag('reduceMotion', false),
    sharePolicy: _oneOf(str('sharePolicy'), const [
      'idleOnly',
      'always',
      'dedicated',
      'scheduled',
    ], 'idleOnly'),
    allowRemoteView: flag('allowRemoteView', true),
    allowUnattended: flag('allowUnattended', false),
    meshOnlyBrowse: flag('meshOnlyBrowse', true),
    mcpProfile: _oneOf(str('mcpProfile'), const [
      'readonly',
      'agent',
      'full',
    ], 'agent'),
    mcpMaxRisk:
        (map['mcpMaxRisk'] is num ? (map['mcpMaxRisk'] as num).toInt() : 2)
            .clamp(Risk.l0.index, Risk.l4.index),
    yieldCpuPct: number('yieldCpuPct', 25).clamp(5, 100),
    terminalFontSize: number('terminalFontSize', 13).clamp(10, 20),
    cursorShape: switch (str('cursorShape')) {
      'block' => CursorShape.block,
      'underline' => CursorShape.underline,
      _ => CursorShape.bar,
    },
    cursorBlink: flag('cursorBlink', true),
    cursorLine: flag('cursorLine', true),
    cursorWidth: number('cursorWidth', 2).clamp(1, 4).round(),
    relayUrl: str('relayUrl'),
    endpoint: str('endpoint'),
    model: str('model'),
    protocol: _protocolFrom(str('protocol')),
    apiKey: str('apiKey'),
    bearerAuth: flag('bearerAuth', false),
  );
}

String _oneOf(String value, List<String> allowed, String fallback) =>
    allowed.contains(value) ? value : fallback;

String _protocolName(AiProtocol p) => switch (p) {
  AiProtocol.openaiChat => 'openai-chat',
  AiProtocol.openaiResponses => 'openai-responses',
  AiProtocol.anthropicMessages => 'anthropic-messages',
};

AiProtocol _protocolFrom(String name) => switch (name) {
  'openai-responses' => AiProtocol.openaiResponses,
  'anthropic-messages' => AiProtocol.anthropicMessages,
  _ => AiProtocol.openaiChat,
};
