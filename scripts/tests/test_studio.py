"""CET Studio functional tests. No existing databases or service tokens are read."""
from contextlib import closing
import http.client
import json
import sqlite3
from pathlib import Path
import sys
import threading
import time
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "studio"))
from cet_studio import LocalServer, Reject, Snapshot, Studio, diagnose


def fixture():
    with closing(sqlite3.connect(":memory:")) as db:
        db.executescript("""
        CREATE TABLE "工单" ("编号" INTEGER, "状态" TEXT, "备注" TEXT, "token" TEXT);
        CREATE TABLE secrets (value TEXT);
        CREATE VIEW projected AS SELECT token FROM 工单;
        CREATE TABLE "双""引号" (k TEXT, data BLOB);
        INSERT INTO "双""引号" VALUES ('ok',x'1234');
        """)
        db.executemany("INSERT INTO 工单 VALUES (?,?,?,?)",
                       [(i, "已完成" if i % 2 else "等待", "note", "never-return-this")
                        for i in range(26)])
        db.execute("INSERT INTO 工单 VALUES (26,'等待','Bearer temporary-value',null)")
        db.commit()
        return db.serialize()


class SnapshotTests(unittest.TestCase):
    def setUp(self):
        self.snap = Snapshot(fixture())
        self.addCleanup(self.snap.close)

    def test_catalog_filter_and_page(self):
        self.assertEqual(set(self.snap.columns), {"工单", '双"引号'})
        self.assertEqual(self.snap.columns["工单"], ["编号", "状态", "备注"])
        self.assertEqual(self.snap.page('双"引号')["rows"], [["ok", "〔二进制 · 2 B〕"]])
        rows = self.snap.page("工单", order="编号", descending=True, limit=4, search="等待")
        self.assertEqual(rows["rows"][0], [26, "等待", "〔已隐藏〕"])
        self.assertTrue(rows["more"])
        self.assertEqual(self.snap.page("工单", offset=24, limit=3)["more"], False)
        self.assertEqual(self.snap.select('SELECT COUNT(*) FROM 工单')["rows"], [[27]])
        self.assertEqual(self.snap.select('SELECT SUM("编号") FROM 工单')["rows"], [[351]])

    def test_authorized_columns_only(self):
        for query in ("SELECT token FROM 工单", "SELECT * FROM 工单", "SELECT * FROM projected",
                      "SELECT * FROM secrets", "SELECT * FROM sqlite_schema",
                      "SELECT 编号 FROM 工单 WHERE token IS NULL", "PRAGMA table_list",
                      "DELETE FROM 工单", "SELECT 1; DELETE FROM 工单"):
            with self.subTest(query=query), self.assertRaises(sqlite3.Error):
                self.snap.select(query)
        with self.assertRaises(Reject):
            self.snap.page("工单", order="token")
        with self.assertRaises(Reject):
            self.snap.page("工单", offset=-1)
        with self.assertRaises(Reject):
            self.snap.page("工单", limit=True)
        self.assertEqual(len(self.snap.page("工单")["rows"]), 27)

    def test_reject_corrupt_and_wal(self):
        for payload in (b"invalid", fixture()[:18] + b"\x02\x02" + fixture()[20:]):
            with self.assertRaises(Reject):
                Snapshot(payload)


class TextTests(unittest.TestCase):
    def test_source_is_not_run(self):
        self.assertFalse(diagnose("python", "raise RuntimeError()")["issues"])
        self.assertFalse(diagnose("toml", "n = 1")["issues"])
        self.assertFalse(diagnose("json", '{"valid": true}')["issues"])
        for lang, src in [("python", "def bad("), ("toml", "[a"), ("json", '{"n":}')]:
            self.assertTrue(diagnose(lang, src)["issues"])
        result = diagnose("python", "token = 'temporary-example'")
        self.assertEqual(result["issues"][0]["line"], 1)
        self.assertNotIn("temporary-example", json.dumps(result))
        with self.assertRaises(Reject):
            diagnose("json", "界" * 50000)
        with self.assertRaises(Reject):
            diagnose("sh", "unused")


class EndpointTests(unittest.TestCase):
    def setUp(self):
        self.db = fixture()
        self.studio = Studio(120, Snapshot(self.db))
        self.addCleanup(self.studio.close)
        self.server = LocalServer(self.studio)
        self.addCleanup(self.server.server_close)
        thread = threading.Thread(target=self.server.serve_forever, args=(0.02,), daemon=True)
        thread.start()
        self.addCleanup(thread.join, 2)
        self.addCleanup(self.server.shutdown)

    def request(self, path, token=None, obj=None, method="POST", extra=None):
        headers = {"Content-Type": "application/json"}
        if token:
            headers["Authorization"] = "Bearer " + token
        if extra:
            headers.update(extra)
        if isinstance(obj, bytes):
            headers["Content-Type"] = "application/octet-stream"
            data = obj
        else:
            data = json.dumps(obj).encode()
        with closing(http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=3)) as client:
            client.request(method, path, data, headers)
            response = client.getresponse()
            return response.status, response.read(), response.getheader("Mcp-Session-Id")

    def test_auth_and_expiry(self):
        status, html, _ = self.request("/", method="GET")
        self.assertEqual(status, 200)
        for key in [self.studio.admin, self.studio.peer]:
            self.assertNotIn(key.encode(), html)
        for path, key in [("/api", self.studio.peer), ("/mcp", self.studio.admin),
                          ("/api", None), ("/snapshot", self.studio.peer)]:
            self.assertEqual(self.request(path, key)[0], 401)
        for h in [{"Host": "local.invalid"}, {"Origin": "https://local.invalid"}]:
            self.assertEqual(self.request("/api", self.studio.admin, {"op": "status"}, extra=h)[0], 403)
        self.studio.deadline = time.monotonic() - 1
        self.assertEqual(self.request("/api", self.studio.admin, {"op": "status"})[0], 410)

    def test_default_does_not_publish_loaded_data(self):
        self.assertEqual(self.request("/snapshot", self.studio.admin, self.db)[0], 200)
        self.assertEqual(self.request("/snapshot", self.studio.admin, b"abc")[0], 400)
        args = {"op": "select", "args": {"sql": "SELECT count(*) FROM 工单"}}
        status, data, _ = self.request("/api", self.studio.admin, args)
        self.assertEqual((status, json.loads(data)["rows"]), (200, [[27]]))
        self.assertEqual(self.studio.status()["tools"], ["code_diagnostics"])
        with self.assertRaises(Reject):
            self.studio.action("db_rows", {"table": "工单"}, peer=True)

    def test_mcp_scoped_calls_and_disconnect(self):
        self.studio.close()
        self.studio = self.server.studio = Studio(60, Snapshot(self.db), True)
        self.addCleanup(self.studio.close)
        self.assertEqual(self.request("/snapshot", self.studio.admin, self.db)[0], 400)
        key = self.studio.peer
        def rpc(method, params, headers=None):
            return self.request("/mcp", key, {"jsonrpc": "2.0", "method": method,
                                "id": 1, "params": params}, extra=headers)
        self.assertEqual(rpc("tools/list", {})[0], 404)
        status, _, session = rpc("initialize", {})
        self.assertEqual(status, 200)
        h = {"Mcp-Session-Id": session}
        self.assertIn(b"db_rows", rpc("tools/list", {}, h)[1])
        for name, args, error in [
            ("db_rows", {"table": "工单", "limit": 2}, False),
            ("db_rows", {"table": "工单", "search": "a"}, True),
            ("db_rows", {"table": "secrets"}, True),
            ("code_diagnostics", {"language": "json", "source": '{"n":2}'}, False),
            ("select", {"sql": "SELECT 1"}, True),
            ("status", {}, True),
        ]:
            status, raw, _ = rpc("tools/call", {"name": name, "arguments": args}, h)
            self.assertEqual(status, 200)
            self.assertNotIn(b"never-return-this", raw)
            self.assertIs(json.loads(raw)["result"]["isError"], error)
        self.assertEqual(self.request("/mcp", key, method="DELETE", extra=h)[0], 204)
        self.assertEqual(rpc("tools/list", {}, h)[0], 404)
        self.assertNotIn("SELECT 1", str(self.studio.status()["events"]))


if __name__ == "__main__":
    unittest.main()
