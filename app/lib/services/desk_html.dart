import 'web_skin.dart';

// No URL credentials, third-party scripts or persistent browser storage.
const deskHtml =
    '''<!doctype html><html lang="zh-CN"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>CET · 本机接入</title><style>$webSkin
body{display:flex;flex-direction:column;min-height:100vh;min-height:100svh}
header{background:var(--paper);border-bottom:1px solid var(--edge);padding:14px clamp(15px,4vw,56px)}
.title{display:flex;align-items:center;gap:16px;font-weight:600}
.title .brand{padding-right:16px;border-right:1px solid var(--edge)}
main{display:flex;flex:1;width:min(100%,1320px);margin:auto;flex-direction:column;padding:clamp(16px,4vw,46px)}
.keyIcon{width:58px;height:58px;color:var(--accent);background:var(--soft);padding:14px;border-radius:17px}
.entry h1{margin-top:16px}
#workspace{width:100%}
.tools{display:flex;flex-wrap:wrap;align-items:center;gap:9px}
#root{max-width:min(100%,290px)}
#query{display:flex;flex:1 1 280px;gap:7px;min-width:0}
#q{flex:1}
#disconnect{margin-left:auto}
#grid{display:grid;grid-template-columns:minmax(0,2fr) minmax(0,3fr);margin-top:22px;overflow:hidden}
.pane{min-width:0}
#preview{border-left:1px solid var(--edge)}
.bar{display:flex;align-items:center;gap:10px;min-height:64px;border-bottom:1px solid var(--edge);padding:12px 18px;font-size:14px}
#skills[aria-pressed=true]{background:var(--soft);color:var(--accent)}
.bar b{flex:1;min-width:0;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;font-weight:600}
.bar button{min-height:34px;padding:6px 10px;font-size:13px;color:var(--accent)}
#current{display:flex;align-items:center;flex-wrap:wrap;gap:4px;letter-spacing:-.02em;margin:18px 0 0;color:var(--sub);font-size:16px}
#current svg{color:var(--accent);margin-right:6px}
#current button{background:none;border-color:transparent;padding:3px 6px;min-height:32px;font-size:inherit;font-weight:500;overflow-wrap:anywhere}
#current button:enabled:hover{background:var(--soft);color:var(--accent)}
#current button:disabled{color:var(--ink);font-weight:600}
#current+div{margin-top:14px}
#rows{padding:8px;overflow:auto;max-height:60vh}
#rows button{border:1px solid transparent;font-weight:450;width:100%;justify-content:start;gap:11px;text-align:left}
#rows button span{flex:1;min-width:0;overflow-wrap:anywhere}
#rows button svg{flex-shrink:0;color:var(--sub)}
#rows button.folder svg{color:var(--accent)}
#rows button:hover{background:var(--inset)}
#rows button[aria-current]{color:var(--accent);background:var(--soft)}
#rows button[aria-current] svg{color:inherit}
#rows p{padding:24px 14px}
pre{margin:0;font:14px/1.75 ui-monospace,Menlo,Consolas,monospace;padding:22px;overflow:auto;white-space:pre-wrap;overflow-wrap:anywhere;min-height:min(54vh,540px);max-height:60vh;background:var(--inset);color:var(--ink)}
pre.empty{font:14px/1.65 system-ui;display:grid;place-items:center;text-align:center;color:var(--sub)}
footer{padding-top:14px}
@media(max-width:720px){
 #grid{grid-template-columns:100%;margin-top:14px}
 #preview{border-left:0;border-top:1px solid var(--edge)}
 #rows{max-height:32vh}pre{min-height:150px}
 #query{order:5;flex-basis:100%}#root{flex:1 1 100%;max-width:none;width:100%}
 .title{gap:10px;font-size:14px}.title .brand{padding-right:10px;font-size:16px;gap:5px}
 .bar{padding:10px 12px}.bar button{min-height:40px}#current{font-size:16px}
}
</style></head><body>
<header class="banner"><div class="title">$webBrand 本机工作区</div><span class="flag" id="state" role="status">等待连接</span></header>
<main>
<form class="sheet entry" id="auth">
<svg viewBox="0 0 24 24" class="keyIcon" stroke="currentColor" fill="none" stroke-linecap="round" stroke-width="1.7" stroke-linejoin="round" aria-hidden="true"><path d="M8.5 13.5a6.5 6.5 0 1 1 4 4L10 20H7v2H2v-5z"/><circle cx="16" cy="8" r="1.5"/></svg>
<h1>连接本机工作区</h1><p>在 CET 客户端的「本机接入中心」复制临时密钥。连接后可查看已授权的目录。</p>
<label for="key">访问密钥</label><input type="password" autocomplete="off" id="key" placeholder="粘贴临时密钥" required>
<button class="primary">连接</button>
<div id="loginError" role="alert" class="notice error"></div>
<footer>仅限本机使用。密钥不会保存在浏览器中。</footer></form>
<section id="workspace" hidden>
<nav class="tools" aria-label="文件操作">
<select id="root" aria-label="授权目录"></select><button id="up">上一级</button>
<form id="query" role="search"><input id="q" type="search" maxlength="200" aria-label="搜索文件名或内容" placeholder="搜索文件名或内容"><button class="primary" id="find">搜索</button></form>
<button id="skills" aria-pressed="false">技能</button><button id="disconnect">断开</button></nav>
<div role="alert" id="status" class="notice error"></div>
<nav id="current" aria-label="当前位置"></nav>
<div id="grid" class="sheet"><section class="pane">
<div class="bar"><b id="count" role="status">文件</b><button id="upload" hidden>新建文本文件</button><input type="file" id="source" hidden></div>
<div id="rows"></div></section>
<section class="pane" id="preview">
<div class="bar"><b id="filename">文本预览</b><button id="save" hidden>下载脱敏文本</button></div>
<pre id="view" tabindex="0" aria-labelledby="filename"></pre>
</section></div>
<footer>预览和下载仅提供脱敏文本。目录与写入权限由 CET 客户端控制。</footer>
</section></main>
'''
    r'''<script>
const el=id=>document.getElementById(id);
let secret='',sid='',seq=0,folder='',roots=[],selected='';
async function rpc(method,params={}){
 const reply=await fetch('/mcp',{method:'POST',headers:{'content-type':'application/json','authorization':'Bearer '+secret,...(sid?{'Mcp-Session-Id':sid}:{})},body:JSON.stringify({jsonrpc:'2.0',id:++seq,method,params})});
 if(!reply.ok)throw Error('连接失败，请检查密钥和有效期');
 if(!sid)sid=reply.headers.get('Mcp-Session-Id');
 const res=await reply.json();if(res.error||res.result.isError)throw Error('请求已拒绝，请检查目录权限、文件大小或同名冲突');return res.result
}
async function tool(name,args){const r=await rpc('tools/call',{name,arguments:args});return JSON.parse(r.content[0].text)}
let revision=0,modeShown='list_directory';
function run(fn){return async e=>{
 e?.preventDefault();
 const notice=el(el('auth').hidden?'status':'loginError');
 notice.textContent='';
 try{await fn()}catch(err){notice.textContent=err.message}
}}
function resetPreview(){
 selected='';el('save').hidden=true;el('filename').textContent='文本预览';
 el('view').className='empty';el('view').textContent='选择一个文本文件查看内容';
}
function fileIcon(dir){
 const svg=document.createElementNS('http://www.w3.org/2000/svg','svg');
 for(const [k,v] of Object.entries({width:18,height:18,viewBox:'0 0 24 24',stroke:'currentColor',fill:'none','stroke-width':1.6,'stroke-linejoin':'round','aria-hidden':true}))svg.setAttribute(k,v);
 const line=document.createElementNS(svg.namespaceURI,'path');
 line.setAttribute('d',dir?'M3 5h7l3 3h8v12H3z M3 11h18':'M5 3h9l5 5v13H5z M13 3v6h6 M8 13h8M8 17h6');
 svg.append(line);return svg;
}
async function show(mode='list_directory'){
 const epoch=++revision,root=el('root').value;
 modeShown=mode;
 el('up').textContent=mode==='list_directory'?'上一级':'返回目录';
 resetPreview();el('rows').replaceChildren();el('count').textContent='正在读取…';
 const breadcrumb=el('current');
 breadcrumb.replaceChildren(fileIcon(true));
 const parts=[root,...folder.split('/').filter(Boolean)];
 for(const [index,part] of parts.entries()){
  if(index)breadcrumb.append(' / ');
  const step=document.createElement('button');
  step.textContent=part;
  step.disabled=index===parts.length-1 && mode==='list_directory';
  step.onclick=run(()=>{folder=parts.slice(1,index+1).join('/');el('q').value='';return show()});
  breadcrumb.append(step);
 }
 el('upload').hidden=!roots.find(x=>x.root===root)?.create;
 el('skills').setAttribute('aria-pressed',mode==='local_skills');
 el('up').disabled=!folder&&mode==='list_directory';
 let data;
 try{data=await tool(mode,mode==='local_skills'?{root}:{root,path:folder,...(mode==='search_files'?{query:el('q').value.trim()}:{})});
 }catch(err){
  if(epoch!==revision)return;
  el('count').textContent='无法读取';throw err;
 }
 if(epoch!==revision)return;
 const rows=data.items||data;
 const title=mode==='local_skills'?'技能':mode==='search_files'?'搜索结果':'文件';
 el('count').textContent=title+' · '+rows.length+(data.limited?'（部分）':'');
 if(!rows.length){
  const message=document.createElement('p');
  message.textContent=mode==='list_directory'?'此目录暂无可显示的文件':'没有匹配项，点「返回目录」查看文件';
  el('rows').append(message);
 }
 for(const entry of rows){
  const path=entry.path||[folder,entry.name].filter(Boolean).join('/');
  const btn=document.createElement('button'),label=document.createElement('span');
  label.textContent=entry.path||entry.name;
  if(entry.directory)btn.className='folder';
  btn.append(fileIcon(entry.directory),label);
  if(entry.line||!entry.directory&&entry.bytes!=null){
   const info=document.createElement('small');
   info.textContent=entry.line?'第 '+entry.line+' 行':entry.bytes>=1024?(entry.bytes/1024).toFixed(1)+' KB':entry.bytes+' B';
   btn.append(info);
  }
  btn.onclick=run(async()=>{
   if(entry.directory){folder=path;el('q').value='';await show();return}
   const request=++revision;
   resetPreview();
   el('rows').querySelector('[aria-current]')?.removeAttribute('aria-current');
   const text=await tool('read_file',{root,path});
   if(request!==revision)return;
   btn.setAttribute('aria-current','true');
   selected=path.split('/').pop();el('filename').textContent=selected;
   el('view').className='';el('view').textContent=text;el('view').scrollTop=0;el('save').hidden=false;
   if(matchMedia('(max-width:720px)').matches)el('preview').scrollIntoView({block:'nearest'});
  });
  el('rows').append(btn);
 }
}
el('auth').onsubmit=run(async()=>{
 const action=el('auth').querySelector('button');
 if(action.disabled)return;
 action.disabled=true;action.textContent='正在连接…';
 try{
  secret=el('key').value.trim();el('key').value='';sid='';
  await rpc('initialize');roots=await tool('list_roots',{});
  el('root').replaceChildren(...roots.map(g=>new Option(g.root+(g.create?' · 可新建':' · 只读'),g.root)));
  await show();
  el('auth').hidden=true;el('workspace').hidden=false;
  el('state').textContent='已连接';el('state').classList.add('good');
 }catch(err){secret=sid='';el('key').focus();throw err}
 finally{action.disabled=false;action.textContent='连接'}
});
el('root').onchange=run(async()=>{folder='';el('q').value='';await show()});
el('up').onclick=run(async()=>{if(modeShown==='list_directory')folder=folder.split('/').slice(0,-1).join('/');el('q').value='';await show()});
el('skills').onclick=run(()=>{el('q').value='';return show(el('skills').getAttribute('aria-pressed')==='true'?'list_directory':'local_skills')});
el('query').onsubmit=run(()=>show(el('q').value.trim()?'search_files':'list_directory'));
el('disconnect').onclick=async()=>{try{await fetch('/mcp',{method:'DELETE',headers:{authorization:'Bearer '+secret,'Mcp-Session-Id':sid}})}finally{location.reload()}};
el('upload').onclick=()=>el('source').click();
el('source').onchange=run(async()=>{const f=el('source').files[0];el('source').value='';if(!f)return;if(f.size>262144)throw Error('最大 256 KiB');const text=new TextDecoder('utf-8',{fatal:true}).decode(await f.arrayBuffer());if(text.includes('\0'))throw Error('仅支持文本');await tool('write_file',{root:el('root').value,path:[folder,f.name].filter(Boolean).join('/'),content:text});await show()});
el('save').onclick=()=>{const a=document.createElement('a');a.href=URL.createObjectURL(new Blob([el('view').textContent],{type:'text/plain'}));a.download=selected+'.txt';a.click();setTimeout(()=>URL.revokeObjectURL(a.href),1000)};
</script></body></html>''';
