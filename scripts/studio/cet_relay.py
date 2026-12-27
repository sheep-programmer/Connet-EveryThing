"""CET encrypted pickup service. No directory, tool or shell routes."""

from collections import deque
import base64
import hashlib
import hmac
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import ssl
import threading
import time
from urllib.parse import quote, urlsplit

from cet_transfers import Problem, basename, normal, number, string, valid


def b64(data):
    return base64.urlsafe_b64encode(data).decode().rstrip("=")


def proof(value):
    return hashlib.sha256(value.encode()).digest()


class PickupServer(ThreadingHTTPServer):
    def __init__(self, *args, **kw):
        self.slots = threading.BoundedSemaphore(12)
        super().__init__(*args, **kw)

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


class Pickup:
    def __init__(self, root, deadline, endpoint=None):
        self.root, self.deadline = root, deadline
        self.lock = threading.Lock()
        self.entries = {}
        self.events = deque(maxlen=80)
        self.closed = False
        self.page = Path(__file__).with_name("receive.html").read_bytes()
        self.server = PickupServer(("127.0.0.1", 0), Recipient, bind_and_activate=False)
        if endpoint:
            host, port, domain, cert, key = endpoint
            addr = urlsplit(domain)
            valid(
                addr.scheme == "https"
                and addr.hostname
                and not addr.username
                and not addr.password
                and not addr.path
                and not addr.query
                and not addr.fragment,
                "公网地址应为完整 HTTPS 来源",
            )
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.minimum_version = ssl.TLSVersion.TLSv1_2
            ctx.load_cert_chain(cert, key)
            self.server.server_address = (host, number(port, 1, 65535))
            self.server.socket = ctx.wrap_socket(
                self.server.socket, server_side=True, do_handshake_on_connect=False
            )
        self.server.server_bind()
        self.server.server_activate()
        self.origin = (
            domain if endpoint else "http://127.0.0.1:" + str(self.server.server_port)
        )
        self.server.box = self
        self.server.timeout = 0.4
        self.server.handle_error = lambda *args: None
        self.thread = threading.Thread(target=self._loop, daemon=True)
        self.thread.start()

    def _loop(self):
        while not self.closed and time.monotonic() < self.deadline:
            self.server.handle_request()
            with self.lock:
                self._expire()

    def _event(self, ident, action):
        self.events.appendleft([time.strftime("%H:%M:%S"), ident[:8], action])

    def _expire(self):
        now = time.monotonic()
        for ident, item in list(self.entries.items()):
            if now >= item["expires"]:
                self.entries.pop(ident)
                self._event(ident, "已到期")
            elif item["request"] and now >= item["until"]:
                item.update(request=None, approved=False)
                self._event(ident, "审批超时")

    def publish(self, name, minutes, count, approval=True):
        from cryptography.hazmat.primitives.ciphers.aead import AESGCM

        name = basename(name)
        source = self.root / name
        valid(type(approval) is bool)
        number(minutes, 1, 60)
        number(count, 1, 10)
        initial = normal(source)
        valid(initial.st_size <= 8 * 1024 * 1024, "文件最多 8 MiB")
        with source.open("rb") as f:
            opened = os.fstat(f.fileno())
            valid(os.path.samestat(initial, opened) and opened.st_nlink == 1)
            payload = f.read(8 * 1024 * 1024 + 1)
            valid(
                len(payload) == initial.st_size
                and os.fstat(f.fileno()).st_mtime_ns == initial.st_mtime_ns
            )
        ident = secrets.token_hex(16)
        token = secrets.token_urlsafe(32)
        code = str(secrets.randbelow(100000000)).zfill(8)
        key = AESGCM.generate_key(bit_length=256)
        nonce = secrets.token_bytes(12)
        cipher = nonce + AESGCM(key).encrypt(nonce, payload, ident.encode())
        with self.lock:
            self._expire()
            valid(not self.closed and len(self.entries) < 6, "同时最多 6 个分享")
            self.entries[ident] = dict(
                name=name,
                data=cipher,
                left=count,
                expires=min(self.deadline, time.monotonic() + 60 * minutes),
                token=proof(token),
                code=proof(code),
                approval=approval,
                attempts=0,
                request=None,
                approved=False,
                until=0,
                stamp=(
                    initial.st_dev,
                    initial.st_ino,
                    initial.st_mtime_ns,
                    initial.st_size,
                ),
            )
            self._event(ident, "创建分享")
        return dict(
            id=ident, link=f"{self.origin}/#{ident}.{token}.{b64(key)}", code=code
        )

    def status(self):
        with self.lock:
            self._expire()
            return dict(
                origin=self.origin,
                events=list(self.events),
                items=[
                    dict(
                        id=k,
                        name=e["name"],
                        left=e["left"],
                        seconds=max(0, int(e["expires"] - time.monotonic())),
                        approval=e["approval"],
                        pending=e["request"] is not None,
                        approved=e["approved"],
                        challenge=e["request"][:8] if e["request"] else "",
                    )
                    for k, e in self.entries.items()
                ],
            )

    def decide(self, id, action, challenge=""):
        with self.lock:
            self._expire()
            item = self.entries.get(id)
            valid(item, "分享已结束")
            if action == "revoke":
                self.entries.pop(id)
                self._event(id, "主动撤销")
            else:
                valid(
                    action in ("allow", "deny")
                    and item["request"]
                    and challenge == item["request"][:8]
                    and not item["approved"],
                    "请求已变化，请刷新",
                )
                if action == "deny":
                    item.update(request=None, approved=False)
                    self._event(id, "已拒绝")
                else:
                    item.update(approved=True, until=time.monotonic() + 45)
                    self._event(id, "已同意一次")
        return self.status()

    def claim(self, ident, token, code, ticket):
        with self.lock:
            self._expire()
            item = self.entries.get(ident)
            if not item or self.closed:
                return 410, None, None
            if not hmac.compare_digest(proof(token), item["token"]):
                return 403, None, None
            if not hmac.compare_digest(proof(code), item["code"]):
                item["attempts"] += 1
                self._event(ident, "口令错误")
                if item["attempts"] >= 5:
                    self.entries.pop(ident)
                    self._event(ident, "错误次数过多，已关闭")
                return 403, None, None
            if item["approval"]:
                if not item["request"]:
                    if ticket:
                        return 409, None, None
                    item.update(
                        request=secrets.token_hex(24), until=time.monotonic() + 90
                    )
                    self._event(ident, "等待确认")
                    return 202, item["request"].encode(), None
                if not hmac.compare_digest(ticket, item["request"]):
                    return 409, None, None
                if not item["approved"]:
                    return 202, ticket.encode(), None
            try:
                current = normal(self.root / item["name"])
                good = (
                    current.st_dev,
                    current.st_ino,
                    current.st_mtime_ns,
                    current.st_size,
                ) == item["stamp"]
            except (OSError, Problem):
                good = False
            if not good:
                self.entries.pop(ident)
                self._event(ident, "源文件已变化")
                return 410, None, None
            item["left"] -= 1
            item.update(request=None, approved=False)
            self._event(ident, "已领取")
            if not item["left"]:
                self.entries.pop(ident)
            return 200, item["data"], item["name"]

    def close(self):
        with self.lock:
            self.closed = True
            self.entries.clear()
        self.server.server_close()
        self.thread.join(5)


class Recipient(BaseHTTPRequestHandler):
    def setup(self):
        self.request.settimeout(4)
        super().setup()

    def log_message(self, *args):
        pass

    def reply(self, code, data=None, name=None, html=False):
        data = data or b""
        self.send_response(code)
        self.send_header(
            "Content-Type",
            "text/html; charset=utf-8" if html else "application/octet-stream",
        )
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
        )
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Content-Length", str(len(data)))
        if name:
            self.send_header("X-File-Name", quote(name, safe=""))
        self.end_headers()
        self.wfile.write(data)

    def allowed(self):
        origin = self.server.box.origin
        return self.headers.get_all("Host", []) == [
            urlsplit(origin).netloc
        ] and self.headers.get_all("Origin", [origin]) == [origin]

    def do_GET(self):
        if self.allowed() and self.path == "/":
            return self.reply(200, self.server.box.page, html=True)
        self.reply(404)

    def do_POST(self):
        if (
            self.path != "/pickup"
            or not self.allowed()
            or "Transfer-Encoding" in self.headers
        ):
            return self.reply(403)
        if (
            len(self.headers.get_all("Content-Length", [])) != 1
            or self.headers.get_content_type() != "application/json"
        ):
            return self.reply(400)
        try:
            length = number(int(self.headers["Content-Length"]), 1, 1024)
            obj = json.loads(self.rfile.read(length))
            args = [
                string(obj[k], 100, k == "ticket")
                for k in ("id", "token", "code", "ticket")
            ]
            valid(all(v.isascii() for v in args))
        except (TypeError, ValueError, KeyError, RecursionError):
            return self.reply(400)
        self.reply(*self.server.box.claim(*args))
