import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'health_feed.dart';
import 'web_skin.dart';

/// This listener only knows the frozen bytes and the decision callback. It
/// cannot forward requests to the daemon, the file system or the Docker API.
class TemporaryLink {
  TemporaryLink._(
    this._server,
    this._payload,
    this._allowed,
    this._lifetime,
    this.name,
  ) {
    _watch.start();
    _timer = Timer(_lifetime, () => unawaited(close()));
    _server.idleTimeout = const Duration(seconds: 5);
    _server.listen(_handle, onError: (Object _) => unawaited(close()));
  }

  static const maxBytes = 8 * 1024 * 1024;
  final HttpServer _server;
  final Uint8List _payload;
  final Future<bool> Function() _allowed;
  final Duration _lifetime;
  final String name;
  final _watch = Stopwatch();
  late final Timer _timer;
  static final _random = Random.secure();
  static String _secret() => base64Url
      .encode(List.generate(32, (_) => _random.nextInt(256)))
      .replaceAll('=', '');
  final String _token = _secret();
  bool _closed = false, _claiming = false, _claimed = false;
  int _inflight = 0;
  HealthFeed? _health;
  int get samples => _health?.samples ?? 0;
  Process? _process;
  Uri? _origin;

  bool get claimed => _claimed;
  bool get closed => _closed;
  Duration get remaining {
    final left = _lifetime - _watch.elapsed;
    return _closed || left.isNegative ? Duration.zero : left;
  }

  Uri get _local =>
      Uri(scheme: 'http', host: '127.0.0.1', port: _server.port, path: '/');
  Uri get link {
    if (_closed || _claimed || _origin == null) throw StateError('链接已失效');
    return _origin!.replace(fragment: _token);
  }

  static Future<TemporaryLink> open({
    required Uint8List data,
    required String name,
    required Duration lifetime,
    required Future<bool> Function() allowed,
    bool public = true,
    NodeLoad? Function()? health,
    bool Function()? cancelled,
  }) async {
    if (data.length > maxBytes ||
        lifetime <= Duration.zero ||
        lifetime > const Duration(minutes: 30)) {
      throw ArgumentError('文件大小或分享时间超出范围');
    }
    if (!await allowed()) throw const LinkFailure('文件已改变或共享权限已收回。');
    final http = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
      backlog: 8,
    );
    final safeName = name.replaceAll(RegExp(r'[\x00-\x1f\x7f/\\]'), '_');
    final s = TemporaryLink._(
      http,
      Uint8List.fromList(data),
      allowed,
      lifetime,
      safeName.isEmpty ? 'download.bin' : safeName,
    );
    if (health != null) s._health = HealthFeed(health, _secret);
    final guard = Timer.periodic(const Duration(milliseconds: 200), (t) {
      if (cancelled?.call() == true) unawaited(s.close());
    });
    try {
      s._origin = public ? await s._tunnel() : s._local;
      if (cancelled?.call() == true || s.remaining == Duration.zero) {
        throw const LinkFailure('分享已取消。');
      }
      return s;
    } catch (_) {
      await s.close();
      rethrow;
    } finally {
      guard.cancel();
    }
  }

  Future<Uri> _tunnel() async {
    const override = String.fromEnvironment('CET_CLOUDFLARED');
    final executable = await findExecutable('cloudflared', override);
    if (executable == null) {
      throw const LinkFailure('未找到 cloudflared。请在这台电脑安装后再生成临时链接。');
    }
    final p = await Process.start(executable, [
      'tunnel',
      '--no-autoupdate',
      '--protocol',
      'http2',
      '--url',
      _local.origin,
    ]);
    _process = p;
    if (_closed) {
      p.kill();
      throw const LinkFailure('分享已取消。');
    }
    final ready = Completer<Uri>();
    Uri? address;
    bool registered = false;
    void line(String text) {
      if (ready.isCompleted) return;
      final match = RegExp(r'https://([a-z0-9-]+)\.trycloudflare\.com(?=\s|$)')
          .firstMatch(text);
      if (match != null) {
        address = Uri.https('${match[1]}.trycloudflare.com', '/');
      }
      if (text.contains('Registered tunnel connection')) registered = true;
      if (registered && address != null) ready.complete(address);
    }

    for (final pipe in [p.stderr, p.stdout]) {
      pipe
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .listen(line, onError: (Object _) => unawaited(close()));
    }
    unawaited(
      p.exitCode.then((_) {
        if (!ready.isCompleted) {
          ready.completeError(
            const LinkFailure('隧道启动失败。请检查网络和 cloudflared 配置。'),
          );
        }
        unawaited(close());
      }),
    );
    return ready.future.timeout(
      const Duration(seconds: 35),
      onTimeout: () => throw const LinkFailure('隧道连接超时，请检查网络后重试。'),
    );
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    _inflight++;
    var invalidate = false;
    try {
      res.headers.set('Cache-Control', 'private, no-store, max-age=0');
      res.headers.set('Referrer-Policy', 'no-referrer');
      res.headers.set('X-Content-Type-Options', 'nosniff');
      res.headers.set('X-Frame-Options', 'DENY');
      res.headers.set('X-Robots-Tag', 'noindex, nofollow');
      res.persistentConnection = false;
      if (_inflight > 12) {
        res.statusCode = 429;
        return;
      }
      if (_closed || _claimed || remaining == Duration.zero) {
        res.statusCode = 410;
        return;
      }
      final origins = req.headers['origin'];
      if (origins != null &&
          (origins.length != 1 || origins.single != _origin?.origin)) {
        res.statusCode = 403;
        return;
      }
      if (req.method == 'GET' && req.uri.path == '/' && !req.uri.hasQuery) {
        final nonce = _secret();
        res.headers.set(
          'Content-Security-Policy',
          "default-src 'none'; connect-src 'self'; script-src 'nonce-$nonce'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'",
        );
        res.headers.contentType = ContentType.html;
        res.write(
          (_health == null ? _page : healthPage).replaceFirst('NONCE', nonce),
        );
        return;
      }
      final health = _health;
      if (health != null) {
        final auth = req.headers['authorization'];
        if (auth == null ||
            auth.length != 1 ||
            auth.first != 'Bearer $_token') {
          res.headers.set('WWW-Authenticate', 'Bearer');
          res.statusCode = 401;
          return;
        }
        if (req.uri.hasQuery) {
          res.statusCode = 404;
          return;
        }
        if (!await _allowed().timeout(
          const Duration(seconds: 5),
          onTimeout: () => false,
        )) {
          res.statusCode = 410;
          invalidate = true;
          return;
        }
        await health.serve(req, () => !_closed && remaining > Duration.zero);
        return;
      }
      if (req.method != 'POST' ||
          req.uri.path != '/receive' ||
          req.uri.hasQuery ||
          req.contentLength > 0) {
        res.statusCode = 404;
        return;
      }
      final auth = req.headers['authorization'];
      if (auth == null || auth.length != 1 || auth.first != 'Bearer $_token') {
        res.statusCode = 403;
        return;
      }
      if (req.contentLength < 0 &&
          await req
              .any((chunk) => chunk.isNotEmpty)
              .timeout(const Duration(seconds: 3), onTimeout: () => true)) {
        res.statusCode = 400;
        return;
      }
      if (_claiming) {
        res.statusCode = 409;
        return;
      }
      _claiming = true;
      invalidate = true;
      final valid = await _allowed().timeout(
        const Duration(seconds: 10),
        onTimeout: () => false,
      );
      if (!valid || _closed || remaining == Duration.zero) {
        res.statusCode = 410;

        return;
      }
      // Consume before writing. A failed client must not get a second use.
      _claimed = true;
      invalidate = false;
      res.headers.contentType = ContentType.binary;
      res.headers.set(
        'Content-Disposition',
        "attachment; filename*=UTF-8''${Uri.encodeComponent(name)}",
      );
      res.contentLength = _payload.length;
      res.add(_payload);
      await res.close().timeout(const Duration(seconds: 15));
      _payload.fillRange(0, _payload.length, 0);
    } catch (_) {
      try {
        res.statusCode = 503;
      } catch (_) {}
      // Interrupted clients cannot replay a claimed download.
    } finally {
      _inflight--;
      try {
        await res.close().timeout(const Duration(seconds: 15));
      } catch (_) {}
      if (invalidate) await close();
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _timer.cancel();
    _process?.kill();
    await _server.close(force: true);
    _payload.fillRange(0, _payload.length, 0);
  }
}

class LinkFailure implements Exception {
  const LinkFailure(this.message);
  final String message;
}

Future<String?> findExecutable(String binary, String override) async {
  final name = Platform.isWindows ? '$binary.exe' : binary;
  for (final path in [
    if (override.isNotEmpty)
      override
    else ...[
      if (!Platform.isWindows) ...[
        '/opt/homebrew/bin/$name',
        '/usr/local/bin/$name',
        '/usr/bin/$name',
      ],
      for (final dir in (Platform.environment['PATH'] ?? '').split(
        Platform.isWindows ? ';' : ':',
      ))
        if (Directory(dir).isAbsolute) '$dir${Platform.pathSeparator}$name',
    ],
  ]) {
    if (File(path).isAbsolute && await File(path).exists()) return path;
  }
  return null;
}

const _page =
    '''<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>CET · 一次性取件</title><style>$webSkin</style></head>
<body class="center"><main class="sheet entry">
<div class="banner">$webBrand<span class="flag">单次下载</span></div>
$webTransfer
<h1>一次性取件</h1>
<p id="status" role="status">此链接仅限下载一次。请确认分享人可信，再将文件保存到本机。</p>
<button id="take" class="primary">接收文件 <svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-linecap="round" stroke-width="2" aria-hidden="true"><path d="M12 3v12m-5-5 5 5 5-5M4 16v4h16v-4"/></svg></button>
<footer>链接只在本页有效。刷新后，请重新打开原链接。</footer></main>
'''
    r'''<script nonce="NONCE">
const k=location.hash.slice(1), state=document.querySelector('#status'), button=document.querySelector('#take');
history.replaceState(null,'','/');
if(!k){button.disabled=true;state.className='error';state.textContent='链接不完整，请向分享人索取完整链接。'}
button.onclick=async()=>{
button.disabled=true;button.textContent='正在接收…';
try{
const r=await fetch('/receive',{method:'POST',headers:{Authorization:'Bearer '+k},body:'',redirect:'error',credentials:'omit'});
if(!r.ok)throw Error();
const a=document.createElement('a');
a.download=decodeURIComponent((r.headers.get('Content-Disposition')||'').split("''").pop())||'download.bin';
a.href=URL.createObjectURL(await r.blob());a.click();setTimeout(()=>URL.revokeObjectURL(a.href),30000);
button.textContent='已接收';state.className='good';state.textContent='文件已送到浏览器，链接已失效。';
}catch{button.textContent='无法接收';state.className='error';state.textContent='链接已失效或传输中断，请联系分享人重新生成。';}
};
</script></body></html>''';
