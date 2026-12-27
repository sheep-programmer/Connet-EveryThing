// Embedded to keep the three isolated listeners self-contained under their CSP.
const webSkin = r'''
:root{
 color-scheme:light;--canvas:#f5f7fa;--paper:#fff;--inset:#edf1f6;--edge:#dbe2eb;--rule:#a7b7cc;
 --ink:#0e1b31;--sub:#40526c;--accent:#174fba;--on:#fff;--soft:#e5eeff;--ok:#006854;--mint:#dff5ef;--error:#a30f37;
 --shadow:0 18px 50px -26px #20355338,0 2px 4px #192a4206;
}
@media(prefers-color-scheme:dark){
 :root{color-scheme:dark;--canvas:#0d131f;--paper:#151f2f;--inset:#101925;--edge:#2a384e;--rule:#51637c;
 --ink:#f2f6ff;--sub:#adbed5;--accent:#96c6ff;--on:#071b3a;--soft:#213b5e;--ok:#60e3c7;--mint:#103831;--error:#ff9bab;
 --shadow:0 18px 50px -26px #0009}
}
*{box-sizing:border-box}
body{margin:0;color:var(--ink);background:var(--canvas);font:15px/1.55 -apple-system,BlinkMacSystemFont,"PingFang SC","Microsoft YaHei",system-ui,sans-serif}
h1,h2,p{margin:0}h1{font-size:clamp(24px,4vw,30px);line-height:1.3;letter-spacing:-.04em;font-weight:650}
p,small,footer{color:var(--sub)}small,footer{font-size:13px}
[hidden]{display:none!important}
input,select,button{min-width:0;min-height:40px;border-radius:10px;border:1px solid var(--rule);font:inherit;font-size:14px;padding:8px 13px;background:var(--paper);color:var(--ink)}
button{border-color:var(--edge);font-weight:550;cursor:pointer;display:inline-flex;align-items:center;justify-content:center;gap:8px}
button.primary{background:var(--accent);color:var(--on);border-color:transparent}
button:disabled{cursor:default;background:var(--inset);color:var(--sub);border-color:var(--edge)}
input::placeholder{color:var(--sub);opacity:1}
:focus-visible{outline:3px solid var(--accent);outline-offset:3px}
@media(hover:hover){button:enabled:hover{border-color:var(--accent)}button.primary:enabled:hover{filter:brightness(1.08)}}
@media(pointer:coarse){input,select,button{min-height:44px;font-size:16px}}
.brand{display:inline-flex;align-items:center;gap:9px;font-size:18px;letter-spacing:-.04em;line-height:1;font-weight:720}
.brand svg{display:block;width:32px;height:32px}
.banner{display:flex;align-items:center;justify-content:space-between;gap:12px}
.flag{display:inline-flex;align-items:center;gap:8px;font-size:13px;font-weight:550;color:var(--sub)}
.flag:before{content:"";display:inline-block;background:currentColor;border-radius:50%;width:7px;height:7px}
.good{color:var(--ok)}.error{color:var(--error)}
.sheet{border:1px solid var(--edge);background:var(--paper);border-radius:20px;box-shadow:var(--shadow);overflow-wrap:anywhere}
.entry{margin:auto;width:min(100%,440px);padding:clamp(22px,5vw,36px)}
.entry h1{margin:24px 0 9px}
.entry p{font-size:14px;line-height:1.75}
.entry label{display:block;font-weight:600;font-size:14px;margin:22px 0 8px}
.entry input,.entry button{width:100%;min-height:48px;font-size:16px}
.entry button{margin:16px 0 0}
.entry footer{margin-top:20px;padding-top:16px;border-top:1px solid var(--edge)}
.center{display:grid;place-items:center;padding:24px 16px;min-height:100vh;min-height:100svh}
.route{width:100%;display:block;margin:26px auto 0;color:var(--accent)}
.notice{font-size:14px;overflow-wrap:anywhere}
.notice:not(:empty){padding:12px 14px;border-radius:10px;background:var(--inset);margin-top:16px}
@media(max-width:420px){.entry{padding:20px}.route{margin-top:16px}.entry h1{margin-top:18px}}
''';

const webBrand =
    r'''<span class="brand"><svg viewBox="8 8 92 92" aria-hidden="true"><rect x="8" y="8" width="92" height="92" rx="22" fill="#13283c"/><g stroke-linecap="round" stroke-linejoin="round" fill="none"><path d="m73 36-19-11-19 11v36l19 11 19-11" stroke="#46c7fa" stroke-width="5"/><path d="m53 44 11 10-11 10" stroke="#ecfaff" stroke-width="5"/></g><g fill="#46c7fa"><circle cx="73" cy="36" r="6"/><circle cx="73" cy="72" r="6"/><circle cx="35" cy="36" r="4.5"/><circle cx="35" cy="72" r="4.5"/></g></svg>CET</span>''';

const webTransfer = r'''<svg class="route" viewBox="0 0 360 98" aria-hidden="true" fill="none" stroke-width="1.8" stroke-linejoin="round" stroke-linecap="round">
 <defs><pattern id="dots" width="12" height="12" patternUnits="userSpaceOnUse"><circle cx="6" cy="6" r=".95" fill="var(--rule)" opacity=".6"/></pattern></defs>
 <rect width="360" height="98" fill="url(#dots)"/>
 <path d="M56 49h248" stroke="currentColor" stroke-dasharray="3 6"/>
 <g stroke="currentColor" fill="var(--paper)"><rect x="28" y="24" width="50" height="50" rx="14"/><rect x="282" y="24" width="50" height="50" rx="14"/>
 <path d="M44 37h12l7 7v17H44zM55 37v8h8M49 50h9m-9 5h6M294 53l4-11h18l4 11v7h-26zM294 52h8l2 3h6l2-3h8"/>
 <path d="M304 47h6M120 45l4 4-4 4m114-8 4 4-4 4" fill="none"/></g>
 <circle cx="180" cy="49" r="42" fill="var(--paper)" stroke="var(--edge)"/>
 <circle cx="180" cy="49" r="34" fill="var(--soft)"/>
 <g stroke="currentColor" stroke-width="2.4"><rect x="167" y="45" width="26" height="20" rx="5" fill="var(--paper)"/><path d="M172 45v-6a8 8 0 0 1 16 0v6m-8 8v5"/></g>
</svg>''';
