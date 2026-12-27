"""Local browser acceptance of CET Studio with disposable fixtures."""
import argparse
from contextlib import closing
import json
import os
from pathlib import Path
import sqlite3
import sys
import threading

from playwright.sync_api import sync_playwright, expect

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "studio"))
from cet_studio import LocalServer, Studio


def create_sample():
    with closing(sqlite3.connect(":memory:")) as db:
        db.execute("CREATE TABLE 任务清单 (编号 TEXT, 节点 TEXT, 任务 TEXT, 状态 TEXT, 耗时秒 INTEGER, token TEXT)")
        records = [
            (f"T-{880+i}", ("Mac Studio", "Windows 11", "Ubuntu", "Pixel 5")[i % 4],
             ("目录授权", "终端回放", "传输校验", "配置同步", "快照备份")[i % 5],
             ("完成", "待审批", "运行中")[i % 3], (i+1)*3, "private-fixture")
            for i in range(28)
        ]
        db.executemany("INSERT INTO 任务清单 VALUES (?,?,?,?,?,?)", records)
        db.commit()
        return db.serialize()


def login(page, key):
    page.fill("#key", key)
    page.click("#login button")
    page.wait_for_selector("#app")


def primary_contrast(page):
    ratios = page.locator("button.primary:visible").evaluate_all("""
    buttons => {
      function luminance(rgb) {
        const [r,g,b]=rgb.match(/[0-9.]+/g).slice(0,3).map(v=>v/255)
          .map(v=>v<=.04045?v/12.92:((v+.055)/1.055)**2.4);
        return .2126*r+.7152*g+.0722*b;
      }
      return buttons.map(button=>{
        const style=getComputedStyle(button);
        const a=luminance(style.color),b=luminance(style.backgroundColor);
        return (Math.max(a,b)+.05)/(Math.min(a,b)+.05);
      });
    }""")
    assert all(ratio >= 4.5 for ratio in ratios), ratios
    return ratios


def exercise(browser, server, capture):
    ctx = browser.new_context(viewport={"width": 1344, "height": 944}, locale="zh-CN")
    page = ctx.new_page()
    page.set_default_timeout(5000)
    calls, errors = [], []
    page.on("request", lambda r: calls.append(r.url))
    page.on("pageerror", lambda e: errors.append(e.name))
    page.goto(server.origin)
    for color in ("dark", "light"):
        page.emulate_media(color_scheme=color)
        assert primary_contrast(page)
    page.fill("#key", server.studio.peer)
    page.click("#login button")
    expect(page.locator("#loginmsg")).to_contain_text("连接失败")
    login(page, server.studio.admin)
    page.set_input_files("#dbfile", {"name": "tasks.sqlite", "mimeType": "application/octet-stream",
                                    "buffer": create_sample()})
    expect(page.locator("#body tr")).to_have_count(12)
    assert "private-fixture" not in page.content() and server.studio.admin not in page.content()
    if capture:
        page.screenshot(path=capture / "studio.png")
    page.click("#next")
    expect(page.locator("#body tr").first).to_contain_text("T-892")
    page.click("#prev")
    expect(page.locator("#body tr").first).to_contain_text("T-880")
    page.fill("#filter", "Pixel")
    expect(page.locator("#body tr")).to_have_count(7)
    page.click("#compactToggle")
    assert page.locator("nav button[aria-label]").count() == 9
    for theme in ("light", "dark", None):
        page.click("#themeToggle")
        assert page.locator("html").get_attribute("data-theme") == theme
        assert primary_contrast(page)
        expect(page.locator("#filter")).to_have_value("Pixel")
        expect(page.locator("#body tr")).to_have_count(7)
    page.click("#compactToggle")
    print("PASS compact navigation, theme changes, contrast and retained filters")
    page.locator("#head button").last.click()
    expect(page.locator("#head button").last).to_contain_text("↑")
    page.locator("#head button").last.click()
    expect(page.locator("#body tr").first).to_contain_text("T-907")
    page.fill("#sql", "SELECT token FROM 任务清单")
    page.click("#run")
    expect(page.locator("#notices")).to_contain_text("权限")
    page.fill("#sql", "SELECT 状态, COUNT(*) AS 数量 FROM 任务清单 GROUP BY 状态")
    page.click("#run")
    expect(page.locator("#body tr")).to_have_count(3)
    with page.expect_download() as saved:
        page.click("#csv")
    assert "数量" in saved.value.path().read_text()
    print("PASS snapshot, pagination, filtering, sorting, SQL denial, aggregate and CSV")
    page.click('[data-view="diagnose"]')
    page.fill("#src", 'def summarize(rows):\n    active = [row for row in rows if row["online"]]\n    return len(active\n')
    page.click("#check")
    expect(page.locator("#issues button")).to_have_count(1)
    page.click("#issues button")
    assert "return len" in page.locator("#src").evaluate("e=>e.value.slice(e.selectionStart,e.selectionEnd)")
    if capture:
        page.screenshot(path=capture / "syntax.png")
    page.select_option("#language", "toml")
    page.fill("#src", 'service = "local"')
    page.click("#check")
    expect(page.locator("#summary")).to_contain_text("未发现问题")
    print("PASS diagnostic text and locate line")
    page.click('[data-view="mask"]')
    # A fixture of fixed color bands makes exact pixel comparisons possible.
    data = page.evaluate("""async () => {
      const c=document.createElement('canvas'); c.width=780; c.height=330;
      const g=c.getContext('2d'); g.fillStyle='#ffffff';g.fillRect(0,0,780,330);
      g.fillStyle='#164a91';g.fillRect(0,0,780,76);g.fillStyle='#ffffff';
      g.font='bold 24px sans-serif';g.fillText('CET    /    测试工单',32,47);
      g.fillStyle='#173150';g.font='22px sans-serif';g.fillText('任务编号',34,143);
      g.fillText('测试编号 001',250,143);g.fillText('执行节点',34,214);
      g.fillText('隔离测试设备',250,214);g.fillText('检查结果',34,286);
      g.fillStyle='#115640';g.fillText('已通过',250,286);
      return [...new Uint8Array(await (await new Promise(cb=>c.toBlob(cb))).arrayBuffer())];
    }""")
    before = len(calls)
    page.set_input_files("#picture", {"name": "lab.png", "mimeType": "image/png", "buffer": bytes(data)})
    page.wait_for_selector("#preview")
    box = page.locator("#preview").bounding_box()
    def mask():
        for x, y in [(229, 100), (461, 160)]:
            page.mouse.move(box["x"] + x*box["width"]/780, box["y"] + y*box["height"]/330)
            if x == 229:
                page.mouse.down()
        page.mouse.up()
    mask()
    expect(page.locator("#save")).to_be_enabled()
    for scheme, expected in [
        ("dark", ["rgb(7, 27, 58)", "rgb(150, 198, 255)"]),
        ("light", ["rgb(255, 255, 255)", "rgb(23, 79, 186)"]),
    ]:
        page.emulate_media(color_scheme=scheme)
        assert page.locator("#save").evaluate("""el=>{
          const s=getComputedStyle(el);return [s.color, s.backgroundColor]
        }""") == expected
        assert primary_contrast(page)
    page.click("#undo")
    expect(page.locator("#save")).to_be_disabled()
    mask()
    if capture:
        page.screenshot(path=capture / "mask.png")
    with page.expect_download() as exported:
        page.click("#save")
    output = exported.value.path().read_bytes()
    assert output.startswith(b"\x89PNG") and output != bytes(data)
    colors = page.evaluate("""async bytes=>{
      const bitmap=await createImageBitmap(new Blob([new Uint8Array(bytes)],{type:'image/png'}));
      const c=document.createElement('canvas'); c.width=780;c.height=330;
      const g=c.getContext('2d');g.drawImage(bitmap,0,0);
      return [[320,120],[16,22],[721,308]].map(([x,y])=>[...g.getImageData(x,y,1,1).data]);
    }""", list(output))
    assert colors == [[18,35,58,255], [22,74,145,255], [255,255,255,255]]
    assert not any(url.startswith('http') for url in calls[before:])
    print("PASS local mask, undo, zero HTTP, exported PNG pixels")
    page.click('[data-view="audit"]')
    config = {"mcpServers": {
        "local": {"url": "http://127.0.0.1:12001/mcp", "headers": {"secret": "never-display"}},
        "alias": {"url": "http://localhost:12001/mcp"},
        "wrong": {"url": "https://example.invalid/mcp"},
        "disabled": {"url": "http://127.0.0.1:12002/mcp", "disabled": True},
        "command": {"url": "http://127.0.0.1:12003/mcp", "command": "ignore"},
    }}
    page.set_input_files("#config", {"name": "tools.json", "mimeType": "application/json",
                                     "buffer": json.dumps(config).encode()})
    expect(page.locator("#found code")).to_have_count(1)
    expect(page.locator("#found code")).to_have_text("http://127.0.0.1:12001/mcp")
    assert "never-display" not in page.content()
    print("PASS local config filtering and deduplication")
    for scheme in ("light", "dark"):
        page.emulate_media(color_scheme=scheme)
        for width in [390, 320, 768, 1360]:
            page.set_viewport_size({"width": width, "height": 830})
            for panel in ["database", "diagnose", "audit", "mask", "grants", "pickup",
                          "sources", "containers", "moves"]:
                page.click(f'[data-view="{panel}"]')
                expect(page.locator(f"#{panel}")).to_be_visible()
                assert page.evaluate("document.documentElement.scrollWidth<=window.innerWidth"), (scheme, width, panel)
                primary_contrast(page)
    page.click("#lock")
    expect(page.locator("#login")).to_be_visible()
    assert not page.locator("#key").input_value()
    assert all(url.startswith((server.origin+"/", "blob:"+server.origin+"/")) for url in calls)
    assert not errors, errors
    ctx.close()
    print("PASS management key isolation, browser locking, 72 layouts")


def check_access(browser, base, token):
    # Only run against a temporary CET test service created by the Dart harness.
    ctx = browser.new_context(viewport={"width": 1200, "height": 840})
    page = ctx.new_page()
    page.set_default_timeout(5000)
    def layouts(name):
        for theme in ("dark", "light"):
            page.emulate_media(color_scheme=theme)
            for width in (320, 390, 768, 1200):
                page.set_viewport_size({"width":width,"height":840})
                assert page.evaluate("document.documentElement.scrollWidth<=innerWidth"), (name, theme, width)
                if os.getenv("CET_UI_SHOTS") and width in (390, 1200):
                    prefix = "phone-" if width == 390 else ""
                    path = Path(os.environ["CET_UI_SHOTS"]) / f"{prefix}{name}-{theme}.png"
                    page.screenshot(path=str(path))
    page.goto(base + "/admin")
    layouts("access")
    page.fill("#key", token)
    page.click("#auth button")
    expect(page.locator("#state")).to_have_text("已连接")
    expect(page.locator("#upload")).to_be_hidden()
    page.locator("#rows .folder").click()
    expect(page.locator("#rows")).to_contain_text("status.txt")
    page.locator("#current").get_by_text("read", exact=True).click()
    expect(page.locator("#rows")).to_contain_text("notes.txt")
    page.get_by_text("notes.txt", exact=False).click()
    expect(page.locator("#view")).to_contain_text("已隐藏")
    assert "temporary-example" not in page.content()
    layouts("files")
    expect(page.locator("#rows [aria-current]")).to_have_count(1)
    expect(page.locator("#filename")).to_have_text("notes.txt")
    page.fill("#q", "testing")
    page.press("#q", "Enter")
    expect(page.locator("#rows button")).to_have_count(1)
    expect(page.locator("#save")).to_be_hidden()
    page.click("#up")
    expect(page.locator("#rows button")).to_have_count(3)
    expect(page.locator("#q")).to_have_value("")
    page.click("#skills")
    expect(page.locator("#rows")).to_contain_text("SKILL.md")
    page.select_option("#root", "write")
    expect(page.locator("#upload")).to_be_visible()
    page.set_input_files("#source", {"name":"added.txt", "mimeType":"text/plain", "buffer":b"approved"})
    page.get_by_text("added.txt", exact=False).click()
    expect(page.locator("#view")).to_have_text("approved")
    with page.expect_download() as download:
        page.click("#save")
    assert download.value.path().read_bytes()==b"approved"
    page.click("#disconnect")
    expect(page.locator("#auth")).to_be_visible()
    ctx.close()
    print("PASS CET admin login, read, masking, search, skills, text creation, download and disconnect")


def main():
    parser=argparse.ArgumentParser()
    parser.add_argument("--chrome", default=os.getenv("CET_TEST_CHROME"))
    parser.add_argument("--captures", type=Path)
    parser.add_argument("--access",action="store_true",help="Use the temporary service supplied on stdin")
    args=parser.parse_args()
    with sync_playwright() as runtime:
        browser=runtime.chromium.launch(headless=True, executable_path=args.chrome)
        try:
            if args.access:
                auth=json.loads(sys.stdin.readline())
                check_access(browser, auth["base"], auth["token"])
                return
            if args.captures:
                args.captures.mkdir(exist_ok=True,parents=True)
            with closing(Studio(90)) as state, LocalServer(state) as server:
                t=threading.Thread(target=server.serve_forever, daemon=True)
                t.start()
                try:
                    exercise(browser, server, args.captures)
                finally:
                    server.shutdown()
                    t.join()
        finally:
            browser.close()


if __name__ == "__main__":
    main()
