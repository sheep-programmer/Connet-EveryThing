"""Single-publisher HTTPS pickup relay. Only forwards validated pickup fields."""

import argparse
from collections import OrderedDict
import hmac
import http.client
from http.server import ThreadingHTTPServer
import json
from pathlib import Path
import re
import secrets
import ssl
import sys
import threading
import time
from urllib.parse import urlsplit

sys.path.append(str(Path(__file__).resolve().parent))
from cet_relay import Recipient
from cet_transfers import normal, valid

MAX_FILE = 8388608 + 28


def secret_file(path):
    file = Path(path)
    info = normal(file)
    valid(
        info.st_size <= 256 and (sys.platform == "win32" or info.st_mode & 0o077 == 0),
        "中继凭据文件仅允许本人访问",
    )
    secret = file.read_text(encoding="ascii").strip()
    valid(re.fullmatch(r"[A-Za-z0-9_-]{43,128}", secret), "中继凭据格式无效")
    return secret


def origin_of(source):
    u = urlsplit(source)
    valid(
        u.scheme == "https"
        and u.hostname
        and u.username is None
        and u.password is None
        and not u.path
        and not u.query
        and not u.fragment,
        "中继需要完整的 HTTPS 来源，不包含路径",
    )
    return u


def fields(obj):
    valid(isinstance(obj, dict) and set(obj) == {"id", "token", "code", "ticket"})
    for k, pattern in (
        ("id", "[a-f0-9]{32}"),
        ("token", "[A-Za-z0-9_-]{43}"),
        ("code", "[0-9]{8}"),
        ("ticket", "(?:[a-f0-9]{48})?"),
    ):
        valid(isinstance(obj[k], str) and re.fullmatch(pattern, obj[k]))
    return [obj[k] for k in ("id", "token", "code", "ticket")]


class Relay:
    def __init__(self, origin, secret):
        origin_of(origin)
        self.page = Path(__file__).with_name("receive.html").read_bytes()
        self.origin, self.secret = origin, secret
        self.cond = threading.Condition()
        self.tasks = OrderedDict()
        self.last_poll = 0.0

    def claim(self, ident, token, code, ticket):
        entry = dict(id=ident, token=token, code=code, ticket=ticket)
        try:
            fields(entry)
        except ValueError:
            return 400, None, None
        with self.cond:
            if time.monotonic() - self.last_poll > 12 or len(self.tasks) >= 12:
                return 503, None, None
            key = secrets.token_hex(16)
            task = self.tasks[key] = {"args": entry, "sent": False, "answer": None}
            self.cond.notify_all()
            try:
                self.cond.wait_for(lambda: task["answer"] is not None, timeout=16)
                return task["answer"] or (503, None, None)
            finally:
                self.tasks.pop(key, None)

    def take(self):
        with self.cond:
            self.last_poll = time.monotonic()
            self.cond.wait_for(
                lambda: any(not t["sent"] for t in self.tasks.values()), timeout=4
            )
            for ident, t in self.tasks.items():
                if not t["sent"]:
                    t["sent"] = True
                    return json.dumps({"job": ident, "args": t["args"]}).encode()
            return b""

    def finish(self, key, code, body, name):
        with self.cond:
            item = self.tasks.get(key)
            if not item or not item["sent"] or item["answer"] is not None:
                return False
            item["answer"] = (code, body, name)
            self.cond.notify_all()
            return True


class BridgeHandler(Recipient):
    def setup(self):
        super().setup()
        self.request.settimeout(12)

    def do_POST(self):
        if self.path == "/pickup":
            return super().do_POST()
        if self.path not in ("/sender/next", "/sender/result") or not self.allowed():
            return self.reply(404)
        h = self.headers
        key = h.get("Authorization", "")
        if (
            not key.isascii()
            or len(h.get_all("Authorization", [])) != 1
            or not hmac.compare_digest(key, "Bearer " + self.server.box.secret)
        ):
            return self.reply(401)
        if h.get("Transfer-Encoding") or len(h.get_all("Content-Length", [])) != 1:
            return self.reply(400)
        try:
            n = int(h["Content-Length"])
            if self.path == "/sender/next":
                if n:
                    return self.reply(400)
                return self.reply(200, self.server.box.take())
            ident = h.get("X-Job", "")
            code = int(h.get("X-Result", "0"))
            valid(
                re.fullmatch("[a-f0-9]{32}", ident)
                and code in (200, 202, 403, 409, 410)
            )
            from urllib.parse import unquote
            from cet_transfers import basename

            name = basename(unquote(h.get("X-Name", ""))) if code == 200 else None
            valid(0 <= n <= MAX_FILE and (code == 200 or n <= 48))
            data = self.rfile.read(n)
            valid(len(data) == n)
            accepted = self.server.box.finish(ident, code, data, name)
            return self.reply(204 if accepted else 410)
        except (TypeError, ValueError):
            return self.reply(400)


class RelayServer(ThreadingHTTPServer):
    def __init__(self, bind, port, origin, cert, key, secret):
        self.box = Relay(origin, secret)
        self.slots = threading.BoundedSemaphore(24)
        super().__init__((bind, port), BridgeHandler, bind_and_activate=False)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        context.load_cert_chain(cert, key)
        self.socket = context.wrap_socket(
            self.socket, server_side=True, do_handshake_on_connect=False
        )
        self.server_bind()
        self.server_activate()

    def process_request(self, request, addr):
        if not self.slots.acquire(False):
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, addr)
        except BaseException:
            self.slots.release()
            raise

    def process_request_thread(self, *args):
        try:
            super().process_request_thread(*args)
        finally:
            self.slots.release()

    def handle_error(self, *args):
        pass


class Sender:
    def __init__(self, box, origin, token_file, cafile=None):
        self.destination = origin_of(origin)
        self.secret = secret_file(token_file)
        self.context = ssl.create_default_context(cafile=cafile)
        self.box = box
        self.box.origin = origin
        self.stop = threading.Event()
        self.online = False
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()

    def _exchange(self, path, body=b"", headers=None):
        h = {"Authorization": "Bearer " + self.secret, **(headers or {})}
        conn = http.client.HTTPSConnection(
            self.destination.hostname,
            self.destination.port or 443,
            context=self.context,
            timeout=12,
        )
        try:
            conn.request("POST", path, body=body, headers=h)
            reply = conn.getresponse()
            valid(reply.status in (200, 204))
            data = reply.read(2049)
            valid(len(data) <= 2048)
            return data
        finally:
            conn.close()

    def _run(self):
        from urllib.parse import quote

        while not self.stop.is_set() and time.monotonic() < self.box.deadline:
            try:
                data = self._exchange("/sender/next")
                self.online = True
                if not data:
                    self.stop.wait(0.1)
                    continue
                task = json.loads(data)
                ident = task["job"]
                valid(isinstance(ident, str) and re.fullmatch("[a-f0-9]{32}", ident))
                if self.stop.is_set():
                    return
                code, body, name = self.box.claim(*fields(task["args"]))
                self._exchange(
                    "/sender/result",
                    body or b"",
                    {
                        "X-Job": ident,
                        "X-Result": str(code),
                        "X-Name": quote(name or "", safe=""),
                    },
                )
            except Exception:
                self.online = False
                self.stop.wait(1.5)

    def close(self):
        self.stop.set()
        self.thread.join(14)


def main():
    parser = argparse.ArgumentParser(description="CET 单工作台取件中继")
    parser.add_argument("--new-key", type=Path)
    parser.add_argument("--bind", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8443)
    parser.add_argument("--origin")
    parser.add_argument("--token-file")
    parser.add_argument("--cert")
    parser.add_argument("--key")
    args = parser.parse_args()
    if args.new_key:
        import os

        with os.fdopen(
            os.open(args.new_key, os.O_WRONLY | os.O_EXCL | os.O_CREAT, 0o600), "w"
        ) as f:
            f.write(secrets.token_urlsafe(32))
        return
    if not all((args.origin, args.token_file, args.key, args.cert)):
        parser.error("需要 HTTPS 地址、证书、私钥和中继凭据文件")
    with RelayServer(
        args.bind,
        args.port,
        args.origin,
        args.cert,
        args.key,
        secret_file(args.token_file),
    ) as server:
        print("CET 取件中继已启动。按 Ctrl+C 退出。", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
