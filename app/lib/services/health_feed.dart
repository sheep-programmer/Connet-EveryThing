import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'web_skin.dart';

/// Deliberately closed schema. No user strings, paths, device identifiers,
/// addresses, environment variables or command transport can enter the feed.
class NodeLoad {
  const NodeLoad(this.cpu, this.memory, this.down, this.up);
  final double cpu, memory, down, up;
  Map<String, Object> toJson() {
    double bounded(double n, double max) =>
        n.isFinite ? (n.clamp(0.0, max) * 100).round() / 100 : 0;
    return {
      'cpu_percent': bounded(cpu, 100),
      'memory_percent': bounded(memory, 100),
      'down_mbps': bounded(down, 1e9),
      'up_mbps': bounded(up, 1e9),
    };
  }
}

class HealthFeed {
  HealthFeed(this.read, this._newSession);
  final NodeLoad? Function() read;
  final String Function() _newSession;
  final _sessions = <String, bool>{};
  final _budget = Stopwatch()..start();
  int _requests = 0;
  int samples = 0;
  static const _protocol = '2025-06-18';
  static const _tool = {
    'name': 'node_health',
    'description': 'Read current CPU, memory utilization and network rates. No device identifiers.',
    'inputSchema': {
      'type': 'object',
      'properties': {},
      'additionalProperties': false,
    },
    'annotations': {
      'readOnlyHint': true,
      'destructiveHint': false,
      'openWorldHint': false,
    },
  };
  void _error(HttpResponse res, Object? id, int code, String message) {
    res.headers.contentType = ContentType.json;
    res.write(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'error': {'code': code, 'message': message},
      }),
    );
  }

  Future<void> serve(HttpRequest req, bool Function() valid) async {
    final res = req.response;
    if (_budget.elapsed >= const Duration(minutes: 1)) {
      _budget.reset();
      _requests = 0;
    }
    if (++_requests > 120) {
      res.statusCode = 429;
      return;
    }
    if (req.uri.path == '/status') {
      if (req.method != 'GET') {
        res.statusCode = 405;
        return;
      }
      final load = valid() ? read() : null;
      if (load == null) {
        res.statusCode = 410;
        return;
      }
      samples++;
      res.headers.contentType = ContentType.json;
      res.write(jsonEncode(load.toJson()));
      return;
    }
    if (req.uri.path != '/mcp') {
      res.statusCode = 404;
      return;
    }
    final session = req.headers.value('Mcp-Session-Id');
    if (req.method == 'DELETE') {
      if (session == null || _sessions.remove(session) == null) {
        res.statusCode = 404;
        return;
      }
      res.statusCode = 204;
      return;
    }
    if (req.method != 'POST') {
      res.headers.set('allow', 'POST, DELETE');
      res.statusCode = 405;
      return;
    }
    if (req.headers.contentType?.mimeType != 'application/json') {
      res.statusCode = 415;
      return;
    }
    final version = req.headers.value('MCP-Protocol-Version');
    if (version != null && version != _protocol) {
      res.statusCode = 400;
      return;
    }
    const max = 16384;
    if (req.contentLength > max) {
      res.statusCode = 413;
      return;
    }
    final body = BytesBuilder(copy: false);
    dynamic json;
    try {
      await for (final chunk in req.timeout(const Duration(seconds: 3))) {
        if (chunk.length + body.length > max) {
          res.statusCode = 413;
          return;
        }
        body.add(chunk);
      }
      json = jsonDecode(utf8.decode(body.takeBytes()));
    } on FormatException {
      res.statusCode = 400;
      _error(res, null, -32700, 'Parse error');
      return;
    } on TimeoutException {
      res.statusCode = 408;
      return;
    }
    if (!valid()) {
      res.statusCode = 410;
      return;
    }
    if (json is! Map || json['jsonrpc'] != '2.0' || json['method'] is! String) {
      res.statusCode = 400;
      _error(res, null, -32600, 'Invalid request');
      return;
    }
    final id = json['id'];
    final method = json['method'];
    final params = json['params'];
    if (method != 'initialize' &&
        (session == null || !_sessions.containsKey(session))) {
      res.statusCode = session == null ? 400 : 404;
      return;
    }
    if (!json.containsKey('id')) {
      if (method == 'notifications/initialized' && session != null) {
        _sessions[session] = true;
      }
      res.statusCode = 202;
      return;
    }
    if (id is! String && id is! int) {
      res.statusCode = 400;
      _error(res, null, -32600, 'Invalid id');
      return;
    }
    void result(Map value) {
      res.headers.contentType = ContentType.json;
      res.write(jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': value}));
    }

    if (method == 'initialize') {
      if (params is! Map ||
          params['protocolVersion'] is! String ||
          params['capabilities'] is! Map ||
          params['clientInfo'] is! Map) {
        _error(res, id, -32602, 'Invalid initialization');
        return;
      }
      if (_sessions.length >= 16) {
        res.statusCode = 429;
        return;
      }
      final issued = _newSession();
      _sessions[issued] = false;
      res.headers.set('Mcp-Session-Id', issued);
      result({
        'protocolVersion': _protocol,
        'capabilities': {
          'tools': {'listChanged': false},
        },
        'serverInfo': {'name': 'cet-health', 'version': '1.0'},
      });
    } else if (method == 'ping') {
      result({});
    } else if (_sessions[session] != true) {
      _error(res, id, -32002, 'Session not initialized');
    } else if (method == 'tools/list') {
      result({
        'tools': [_tool],
      });
    } else if (method == 'tools/call') {
      if (params is! Map ||
          params['name'] != 'node_health' ||
          (params.containsKey('arguments') &&
              (params['arguments'] is! Map ||
                  (params['arguments'] as Map).isNotEmpty))) {
        _error(
          res,
          id,
          -32602,
          'Only node_health without arguments is available',
        );
        return;
      }
      final load = read();
      if (load == null) {
        res.statusCode = 410;
        return;
      }
      samples++;
      final value = load.toJson();
      result({
        'content': [
          {'type': 'text', 'text': jsonEncode(value)},
        ],
        'structuredContent': value,
        'isError': false,
      });
    } else {
      _error(res, id, -32601, 'Method not found');
    }
  }
}

const healthPage =
    '''<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>CET · 实时监控</title>
<style>$webSkin
main{width:min(100%,920px)}
header{padding-bottom:20px;border-bottom:1px solid var(--edge)}
h1{margin:24px 0 6px}
section{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));margin:24px 0 16px}
article{min-width:0;padding:clamp(18px,3vw,30px);--line:var(--accent)}
article:nth-child(2){--line:var(--ok);border-left:1px solid var(--edge)}
article h2{font-size:15px;font-weight:550;color:var(--sub);display:flex;gap:10px;align-items:center}
article h2:before{content:"";background:var(--line);width:15px;height:3px;border-radius:2px}
strong{font-weight:550;font-size:clamp(30px,4vw,44px);font-variant-numeric:tabular-nums;letter-spacing:-.045em}
.trace{width:100%;height:126px;display:block;margin-top:12px;overflow:visible;background:repeating-linear-gradient(to bottom,var(--edge) 0 1px,transparent 1px 25%);border-bottom:1px solid var(--edge)}
.trace polyline{fill:none;stroke:var(--line);stroke-width:2.5;vector-effect:non-scaling-stroke}
.trace circle{fill:var(--line);stroke:var(--paper);stroke-width:1}
.scale,.speed{display:flex;align-items:center;justify-content:space-between;gap:8px;font-size:12px;color:var(--sub);margin-top:8px}
.speed{grid-column:1/-1;margin:0;padding:18px clamp(18px,3vw,30px);border-top:1px solid var(--edge);font-size:14px;flex-wrap:wrap}
.speed span{font-variant-numeric:tabular-nums;font-size:16px;color:var(--ink)}
.speed b{font-weight:600}.speed i{font-style:normal;color:var(--accent)}
.speed span+span i{color:var(--ok)}
@media(max-width:590px){section{grid-template-columns:minmax(0,1fr);margin-top:16px}article:nth-child(2){border-left:none;border-top:1px solid var(--edge)}.trace{height:78px}.speed{display:grid}.speed span{font-size:15px}h1{margin-top:14px}header{padding-bottom:12px}}
</style></head>
<body class="center"><main><header class="banner">$webBrand<span class="flag" id="state" role="status">正在连接</span></header>
<h1>节点负载</h1>
<p id="rate">只读监控，每 3 秒更新一次。</p>
<section class="sheet">
<article><h2>CPU 占用</h2><strong id="cpu">—</strong>
<svg class="trace" viewBox="0 0 300 100" preserveAspectRatio="none" aria-hidden="true"><polyline id="processor"/><circle cx="300" cy="0" r="0"/></svg>
<div class="scale"><span>2 分钟前</span><span>现在</span></div></article>
<article><h2>内存占用</h2><strong id="mem">—</strong>
<svg class="trace" viewBox="0 0 300 100" preserveAspectRatio="none" aria-hidden="true"><polyline id="ram"/><circle cx="300" cy="0" r="0"/></svg>
<div class="scale"><span>2 分钟前</span><span>现在</span></div></article>
<div class="speed">网络速率<span><i>↓</i> 接收 <b id="down">—</b> Mbps</span><span><i>↑</i> 发送 <b id="up">—</b> Mbps</span></div>
</section>
<footer>关闭页面后会清除本次记录。请勿转发完整链接。</footer></main>
'''
    r'''<script nonce="NONCE">
const key=location.hash.slice(1), $=id=>document.getElementById(id), data=[];
history.replaceState(null,'','/');
function stop(reason,message){
 $('state').className='flag error';$('state').textContent=reason;$('rate').textContent=message;
 for(const id of ['cpu','mem','down','up'])$(id).textContent='—';
 for(const id of ['processor','ram']){
  $(id).removeAttribute('points');
  $(id).nextElementSibling.setAttribute('r',0);
 }
}
async function update(){
 if(!key){stop('缺少凭据','请重新打开分享人发送的完整链接。');return}
 try{
  const r=await fetch('/status',{headers:{Authorization:'Bearer '+key},redirect:'error',credentials:'omit',cache:'no-store'});
  if(!r.ok)throw Error();
  const s=await r.json(), now=Date.now();
  data.push({...s,time:now});
  while(data.length>41||data[0].time<now-120000)data.shift();
  $('state').className='flag good';
  $('state').textContent='在线 · '+new Date(now).toLocaleTimeString();
  $('cpu').textContent=s.cpu_percent.toFixed(1)+'%';$('mem').textContent=s.memory_percent.toFixed(1)+'%';
  $('down').textContent=s.down_mbps.toFixed(2);$('up').textContent=s.up_mbps.toFixed(2);
  for(const [id,field] of [['processor','cpu_percent'],['ram','memory_percent']]){
   const points=data.map(v=>[300-(now-v.time)/400,100-v[field]]);
   const line=$(id),marker=line.nextElementSibling;
   line.setAttribute('points',points.map(v=>v.join(',')).join(' '));
   marker.setAttribute('cy',100-s[field]);marker.setAttribute('r',3.5);
  }
  setTimeout(update,3000);
 }catch{stop('连接已断开','读数已停止更新，请联系分享人。')}
}
update();
</script></body></html>''';
