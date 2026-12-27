"""Exercise the local sharing surfaces using only disposable fixtures."""
from contextlib import closing
import json
import os
from pathlib import Path
import sys
import tempfile
import time

from playwright.sync_api import expect, sync_playwright

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "studio"))
from cet_relay import Pickup


def inspect(page, name):
    assert page.evaluate("location.hash==='' && !document.querySelector('script[src]')")
    for width in (320, 390, 768, 1280):
        page.set_viewport_size({"width": width, "height": 815})
        assert page.evaluate("document.documentElement.scrollWidth<=innerWidth"), (name, width)
        if width == (390 if name == "phone-pickup" else 1280) and os.getenv("CET_UI_SHOTS"):
            page.screenshot(path=str(Path(os.environ["CET_UI_SHOTS"]) / (name + ".png")))


def run(browser, links, box):
    page = browser.new_page(color_scheme="light", reduced_motion="reduce", locale="zh-CN")
    errors = []
    page.on("pageerror", lambda e: errors.append(e.name))
    page.set_default_timeout(4500)
    page.goto(links["live"])
    expect(page.locator("#cpu")).to_have_text("18.5%")
    expect(page.locator("#down")).to_have_text("9.75")
    inspect(page, "health")
    page.emulate_media(color_scheme="dark")
    inspect(page, "health-dark")
    page.route("**/status", lambda route: route.fulfill(status=410))
    expect(page.locator("#state")).to_have_text("连接已断开", timeout=7000)
    expect(page.locator("#cpu")).to_have_text("—")
    assert not page.locator("#processor").get_attribute("points")
    page.goto(links["file"])
    inspect(page, "take-dark")
    page.emulate_media(color_scheme="light")
    inspect(page, "take")
    with page.expect_download() as pending:
        page.locator("#take").click()
    assert pending.value.path().read_bytes() == bytes([1, 2, 3])
    expect(page.locator("#take")).to_be_disabled()

    claim = box.publish("sample.txt", 2, 1, approval=True)
    page.goto(claim["link"])
    inspect(page, "phone-pickup")
    page.emulate_media(color_scheme="dark")
    inspect(page, "pickup-dark")
    page.fill("#code", claim["code"])
    page.click("form button")
    expect(page.locator("#msg")).to_contain_text("等待发送方批准")
    expect(page.locator("#code")).to_have_value("")
    with page.expect_download() as pending:
        box.decide(claim["id"], "allow", box.status()["items"][0]["challenge"])
    assert pending.value.path().read_bytes() == b"sample"
    expect(page.locator("#msg")).to_contain_text("已验证下载内容")
    page.reload()
    expect(page.locator("form button")).to_be_disabled()
    assert not errors, errors
    page.close()
    print("PASS sharing, 24 theme and viewport combinations, stale readings, approval and downloads")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp, sync_playwright() as pw:
        (Path(tmp) / "sample.txt").write_bytes(b"sample")
        with closing(Pickup(Path(tmp), time.monotonic() + 80)) as pickup:
            browser = pw.chromium.launch(headless=True, executable_path=os.getenv("CET_TEST_CHROME"))
            try:
                run(browser, json.load(sys.stdin), pickup)
            finally:
                browser.close()
