import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../design/tokens.dart';
import '../design/widgets/term.dart';

class AndroidRemoteAccess extends StatefulWidget {
  const AndroidRemoteAccess({super.key});
  @override
  State<AndroidRemoteAccess> createState() => _AndroidRemoteAccessState();
}

class _AndroidRemoteAccessState extends State<AndroidRemoteAccess>
    with WidgetsBindingObserver {
  static const _channel = MethodChannel('dev.cet.cet_app/host');
  Map _status = const {};
  bool _busy = false;
  bool _refreshing = false;
  String? _error;
  Timer? _poll;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refresh());
    _poll = Timer.periodic(const Duration(seconds: 1), (_) => _refresh());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _poll?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_refresh());
  }

  Future<void> _refresh() async {
    if (_refreshing) return;
    _refreshing = true;
    try {
      final value = await _channel.invokeMapMethod<String, Object?>(
        'remoteAccessStatus',
      );
      if (mounted) setState(() => _status = value ?? const {});
    } catch (error) {
      if (mounted) setState(() => _error = '读取授权状态失败：$error');
    } finally {
      _refreshing = false;
    }
  }

  Future<void> _invoke(String method) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _channel.invokeMethod<Object?>(method);
    } on PlatformException catch (error) {
      if (mounted) setState(() => _error = error.message ?? '系统授权未完成');
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        await _refresh();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    Widget status(IconData icon, String title, String label, bool active) =>
        Row(
          children: [
            Icon(icon, color: active ? c.brand : c.textMuted, size: 18),
            const SizedBox(width: 10),
            Expanded(child: Text(title, style: context.text.bodyMedium)),
            Text(
              label,
              style: context.text.labelSmall?.copyWith(
                color: active ? c.brand : c.textMuted,
              ),
            ),
          ],
        );
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('让此手机成为被控设备', style: context.text.titleSmall),
          const SizedBox(height: 6),
          Text(
            '先在系统中授权，再由你逐次批准远端查看或控制。声音只采集允许共享的媒体播放。',
            style: context.text.bodySmall,
          ),
          const SizedBox(height: 16),
          status(
            Icons.cast_rounded,
            '屏幕',
            _status['screen'] == true ? '共享中' : '未共享',
            _status['screen'] == true,
          ),
          const SizedBox(height: 12),
          status(
            Icons.volume_up_rounded,
            '系统声音',
            _status['audio'] == true ? '已授权' : '未授权',
            _status['audio'] == true,
          ),
          const SizedBox(height: 12),
          status(
            Icons.touch_app_rounded,
            '远程控制',
            _status['input'] == true ? '已启用' : '未启用',
            _status['input'] == true,
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              TermAction(
                _status['screen'] == true ? '停止共享' : '共享屏幕与声音',
                key: const ValueKey('android-share-screen'),
                tone: ActionTone.primary,
                onTap: _busy
                    ? null
                    : () => _invoke(
                        _status['screen'] == true
                            ? 'stopScreenCapture'
                            : 'requestScreenCapture',
                      ),
              ),
              TermAction(
                _status['input'] == true ? '关闭远程控制' : '开启远程控制',
                key: const ValueKey('android-enable-control'),
                onTap: _busy
                    ? null
                    : () => _invoke(
                        _status['input'] == true
                            ? 'disableRemoteControl'
                            : 'openAccessibility',
                      ),
              ),
              TermAction('刷新授权', onTap: _busy ? null : _refresh),
            ],
          ),
          if (_busy)
            const Padding(
              padding: EdgeInsets.only(top: 12),
              child: Text('请在系统页面中完成授权…'),
            ),
          if (_error != null || _status['message'] != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                _error ?? '${_status['message']}',
                style: TextStyle(color: c.critical),
              ),
            ),
        ],
      ),
    );
  }
}
