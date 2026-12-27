"""Isolated tests for scoped credentials and the direct and relayed pickup paths."""

import base64
from contextlib import ExitStack, closing
import http.client
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from urllib.parse import urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "studio"))
from cet_studio import Studio
from cet_bridge import RelayServer
from cet_transfers import Transfers, Problem
from cet_data import DataSources
from cryptography.hazmat.primitives.ciphers.aead import AESGCM


def port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class ConsoleTests(unittest.TestCase):
    def setUp(self):
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.root = Path(self.stack.enter_context(tempfile.TemporaryDirectory()))
        self.file = self.root / "任务.csv"
        self.file.write_bytes(os.urandom(131337))

    def launch(self, app):
        t = threading.Thread(target=app.serve_forever, daemon=True)
        t.start()
        self.stack.callback(t.join, 4)
        self.stack.callback(app.shutdown)

    def test_watched_configs_only_consume_plain_local_urls(self):
        config = self.root / "client.json"
        app = Studio(60, config_files=[config])
        self.stack.callback(app.close)
        self.assertEqual(app.discover()["skipped"], 1)
        config.write_text(
            json.dumps(
                {
                    "mcpServers": {
                        "local": {
                            "url": "http://localhost:5517/mcp",
                            "headers": {"Authorization": "hidden-test"},
                        },
                        "duplicate": {"url": "http://127.0.0.1:5517/mcp"},
                        "external": {"url": "https://example.invalid/mcp"},
                        "command": {
                            "url": "http://127.0.0.1:5519/mcp",
                            "command": "ignored",
                        },
                    }
                }
            )
        )
        self.assertEqual(app.discover()["addresses"], ["http://127.0.0.1:5517/mcp"])
        config.write_text('{"servers": {}}')
        self.assertEqual(app.discover()["addresses"], [])

    def test_independent_clients(self):
        app = Studio(300)
        self.stack.callback(app.close)
        first = app.issue("one", ["code_diagnostics"], 1)
        second = app.issue("two", ["code_diagnostics"], 3)
        self.assertNotIn(first["token"], str(app.clients_view()))
        self.assertNotIn(app.peer, str(app.status()))
        with self.assertRaises(Problem):
            app.issue("none", ["db_rows"], 1)

        def call(owner, method, sid=None):
            return app.rpc({"jsonrpc": "2.0", "id": 1, "method": method}, sid, owner)

        sid = call(first["id"], "initialize")[2]
        self.assertEqual(call(second["id"], "tools/list", sid)[0], 404)
        app.revoke(first["id"])
        self.assertEqual(call(first["id"], "ping", sid)[0], 401)
        app.clients[second["id"]]["expires"] = time.monotonic() - 1
        self.assertIsNone(app.identify("Bearer " + second["token"]))

    def test_no_management_from_tools(self):
        app = Studio(300, workspace=self.root)
        self.stack.callback(app.close)
        key = app.issue("audit", ["code_diagnostics"], 1)["id"]
        sid = app.rpc({"jsonrpc": "2.0", "id": 1, "method": "initialize"}, None, key)[2]
        for name in [
            "transfer_list",
            "transfer_probe",
            "docker_launch",
            "data_attach",
            "pickup_new",
            "issue",
            "revoke",
        ]:
            reply = app.rpc(
                {
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": {"name": name},
                },
                sid,
                key,
            )
            self.assertTrue(reply[1]["result"]["isError"])

    def test_summary_tools_require_separate_grant(self):
        app = Studio(600, workspace=self.root, docker=True)
        self.stack.callback(app.close)
        self.assertNotIn("transfer_summary", app.clients["initial"]["tools"])
        key = app.issue(
            "audit", ["transfer_summary", "pickup_summary", "sandbox_summary"], 2
        )["id"]
        sid = app.rpc({"jsonrpc": "2.0", "id": 1, "method": "initialize"}, None, key)[2]
        for name in ("transfer_summary", "pickup_summary", "sandbox_summary"):
            obj = app.rpc(
                {
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": {"name": name},
                },
                sid,
                key,
            )[1]
            self.assertFalse(obj["result"]["isError"])
            self.assertNotIn(str(self.root), str(obj))
        app.revoke(key)
        self.assertEqual(
            app.rpc({"jsonrpc": "2.0", "id": 3, "method": "tools/list"}, sid, key)[0],
            401,
        )

    def test_data_boundaries(self):
        db = DataSources()
        with self.assertRaises(Problem):
            db.attach("postgres", "db.example", 5432, "test", "", "test", tls=False)
        with self.assertRaises(Problem):
            db.page("unknown", "accounts")
        with self.assertRaises(Problem):
            Transfers._validate(
                dict(
                    host="127.0.0.1",
                    port=22,
                    user="lab",
                    local="../other",
                    remote="/safe",
                    direction="up",
                    fingerprint="x",
                )
            )

    def test_cancel_and_reject_source_change(self):
        app = Studio(600, workspace=self.root)
        self.stack.callback(app.close)
        b = app.pickup
        for action in ["revoke", "deny", "changed", "expiry", "attempts"]:
            claim = b.publish(self.file.name, 2, 2)
            ident, auth, _ = urlsplit(claim["link"]).fragment.split(".")
            args = (ident, auth, claim["code"])
            if action == "attempts":
                wrong = "00000001" if claim["code"] != "00000001" else "00000000"
                for _ in range(5):
                    self.assertEqual(b.claim(ident, auth, wrong, "")[0], 403)
                self.assertEqual(b.claim(*args, "")[0], 410)
                continue
            status, ticket, _ = b.claim(*args, "")
            self.assertEqual(status, 202)
            ticket = ticket.decode()
            with self.assertRaises(Problem):
                b.decide(ident, "allow", "wrong-id")
            if action == "revoke":
                b.decide(ident, "revoke")
            elif action == "deny":
                b.decide(ident, "deny", ticket[:8])
            elif action == "expiry":
                b.entries[ident]["expires"] = time.monotonic() - 1
            else:
                b.decide(ident, "allow", ticket[:8])
                self.file.write_bytes(b"source changed")
            self.assertEqual(
                b.claim(*args, ticket)[0], 409 if action == "deny" else 410
            )
        self.assertNotIn(auth, str(b.status()))

    def secure(self, relay):
        cert, key, secret = [self.root / name for name in (".cert", ".key", ".secret")]
        work = self.root / "transfer"
        work.mkdir()
        sample = work / "fixture.csv"
        sample.write_bytes(self.file.read_bytes())
        subprocess.run(
            [
                shutil.which("openssl"),
                "req",
                "-x509",
                "-newkey",
                "rsa:2048",
                "-nodes",
                "-days",
                "1",
                "-keyout",
                key,
                "-out",
                cert,
                "-subj",
                "/CN=localhost",
                "-addext",
                "subjectAltName=IP:127.0.0.1",
            ],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        ctx = ssl.create_default_context(cafile=cert)
        local = port()
        origin = "https://127.0.0.1:" + str(local)
        if relay:
            token = secrets.token_urlsafe(32)
            secret.write_text(token)
            secret.chmod(0o600)
            endpoint = self.stack.enter_context(
                RelayServer("127.0.0.1", local, origin, cert, key, token)
            )
            self.launch(endpoint)
            app = Studio(600, workspace=work, relay=(origin, secret, cert))
        else:
            app = Studio(
                600, workspace=work, endpoint=("127.0.0.1", local, origin, cert, key)
            )
        self.stack.callback(app.close)
        if relay:
            for _ in range(120):
                if endpoint.box.last_poll:
                    break
                time.sleep(0.05)
            self.assertGreater(endpoint.box.last_poll, 0)
        box = app.pickup
        link = box.publish(sample.name, 2, 1, False)
        ident, bearer, aes = urlsplit(link["link"]).fragment.split(".")

        def request(path="/pickup"):
            with closing(
                http.client.HTTPSConnection("127.0.0.1", local, context=ctx, timeout=12)
            ) as c:
                c.request(
                    "POST",
                    path,
                    json.dumps(
                        dict(id=ident, token=bearer, code=link["code"], ticket="")
                    ),
                    {"Content-Type": "application/json", "Origin": origin},
                )
                r = c.getresponse()
                return r.status, r.read()

        self.assertNotEqual(request("/api")[0], 200)
        self.assertNotEqual(request("/sender/next")[0], 200)
        results = []

        def receive():
            results.append(request())

        threads = [threading.Thread(target=receive) for _ in range(2)]
        for t in threads:
            t.start()
        for t in threads:
            t.join(16)
        self.assertEqual(sorted(code for code, _ in results), [200, 410])
        data = next(data for status, data in results if status == 200)
        self.assertEqual(
            AESGCM(base64.urlsafe_b64decode(aes + "=")).decrypt(
                data[:12], data[12:], ident.encode()
            ),
            sample.read_bytes(),
        )
        self.assertEqual(request()[0], 410)

    def test_https_direct(self):
        self.secure(False)

    def test_https_outbound_relay(self):
        self.secure(True)


if __name__ == "__main__":
    unittest.main()
