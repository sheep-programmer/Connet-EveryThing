#!/usr/bin/env python3
"""CET local workbench with opt-in transfer, data source and isolated Docker features."""

import argparse
import ast
from collections import deque
from contextlib import closing
import hmac
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import math
from pathlib import Path
import re
import secrets
import sqlite3
import threading
import time
import tomllib
import warnings
import sys

# -I excludes the application directory. Only load the packaged siblings.
sys.path.append(str(Path(__file__).resolve().parent))
from cet_transfers import (
    Problem,
    Transfers,
    normal,
    local_files,
    number,
    probe,
    secure_root,
    string,
    valid,
)
from cet_data import DataSources
from cet_docker import DockerPool
from cet_relay import Pickup

LIMIT = 64 * 1024 * 1024
MAX_TEXT = 128 * 1024
SENSITIVE = re.compile(
    r"pass(word|phrase|wd)?|secret|credential|cookie|token|private[_ -]?key|api[_ -]?key|"
    r"auth(entication|orization)?|session|密钥|密码|口令|令牌",
    re.I,
)
CREDENTIAL = re.compile(
    r"-----BEGIN [^-\n]*PRIVATE KEY-----|\bBearer\s+|\b(sk-|ghp_|github_pat_|glpat-|AKIA)[\w-]{10,}|"
    r"(password|passphrase|secret|authorization|cookie|token|api[_-]?key)['\"]?\s*[:=]",
    re.I,
)


class Reject(ValueError):
    """Messages are safe to display. Parser errors and paths stay local."""


def text(value, cap=512):
    if not isinstance(value, str) or len(value) > cap or "\0" in value:
        raise Reject("文本过长或格式有误")
    value.encode("utf-8")
    return value


def numeric(value, low, high):
    if type(value) is not int or not low <= value <= high:
        raise Reject("分页参数超出范围")
    return value


def diagnose(language, source):
    text(source, MAX_TEXT)
    if len(source.encode()) > MAX_TEXT:
        raise Reject("代码最多 128 KiB")
    errors = []
    try:
        if language == "python":
            with warnings.catch_warnings():
                warnings.simplefilter("ignore")
                compile(
                    source,
                    "<input>",
                    "exec",
                    flags=ast.PyCF_ONLY_AST,
                    dont_inherit=True,
                )
        elif language == "json":

            def invalid_constant(_):
                raise Reject("JSON 包含非标准数字")

            json.loads(source, parse_constant=invalid_constant)
        elif language == "toml":
            tomllib.loads(source)
        else:
            raise Reject("请选择 Python、JSON 或 TOML")
    except (SyntaxError, json.JSONDecodeError, tomllib.TOMLDecodeError) as exc:
        line = getattr(exc, "lineno", None)
        col = getattr(exc, "offset", None) or getattr(exc, "colno", None)
        if isinstance(exc, tomllib.TOMLDecodeError) and not line:
            pos = re.search(r"at line (\d+), column (\d+)", str(exc))
            if pos:
                line, col = map(int, pos.groups())
        errors.append(
            dict(line=line, column=col, message="语法有误，请检查括号、引号或缩进")
        )
    except (RecursionError, OverflowError):
        errors.append(dict(line=None, column=None, message="嵌套过深或数值过大"))
    for no, line in enumerate(source.splitlines(), 1):
        if len(errors) >= 40:
            break
        if line.startswith(("<<<<<<< ", ">>>>>>> ", "=======")):
            errors.append(dict(line=no, column=1, message="存在合并冲突标记"))
        elif CREDENTIAL.search(line):
            errors.append(
                dict(line=no, column=None, message="可能包含敏感信息，请核对")
            )
    return dict(lines=source.count("\n") + 1, issues=errors)


def quote(identifier):
    return '"' + identifier.replace('"', '""') + '"'


def render_cell(value):
    if isinstance(value, bytes):
        return f"〔二进制 · {len(value)} B〕"
    if isinstance(value, str):
        sample = value[:512]
        if CREDENTIAL.search(sample) or SENSITIVE.search(sample):
            return "〔已隐藏〕"
        return sample + ("…" if len(value) > 512 else "")
    if isinstance(value, int) and abs(value) > 2**53 - 1:
        return str(value)
    if isinstance(value, float) and not math.isfinite(value):
        return str(value)
    return value


class Snapshot:
    """Inspect a standalone database copy in RAM. Never open its source as SQLite."""

    def __init__(self, data):
        if (
            not 100 <= len(data) <= LIMIT
            or not data.startswith(b"SQLite format 3\0")
            or data[18:20] != b"\x01\x01"
        ):
            raise Reject("需要完整、非 WAL 模式的 SQLite 快照，最多 64 MiB")
        if not hasattr(sqlite3.Connection, "deserialize"):
            raise Reject("当前 Python 缺少 SQLite 内存载入功能")
        db = sqlite3.connect(":memory:", check_same_thread=False, cached_statements=0)
        try:
            db.deserialize(data)
            db.execute("PRAGMA trusted_schema=OFF")
            db.execute("PRAGMA temp_store=MEMORY")
            db.execute("PRAGMA query_only=ON")
            db.setlimit(sqlite3.SQLITE_LIMIT_LENGTH, 1 << 20)
            db.setlimit(sqlite3.SQLITE_LIMIT_COLUMN, 256)
            db.setlimit(sqlite3.SQLITE_LIMIT_EXPR_DEPTH, 96)
            db.setlimit(sqlite3.SQLITE_LIMIT_ATTACHED, 0)
            db.setlimit(sqlite3.SQLITE_LIMIT_SQL_LENGTH, 16384)
            end = time.monotonic() + 1.5
            db.set_progress_handler(lambda: int(time.monotonic() >= end), 1000)
            self.columns = {}
            for schema, name, kind, width, *_ in db.execute("PRAGMA table_list"):
                if (
                    schema != "main"
                    or kind != "table"
                    or name.lower().startswith("sqlite_")
                    or SENSITIVE.search(name)
                    or len(name) > 120
                    or width > 64
                ):
                    continue
                cols = [
                    c
                    for c, hidden in db.execute(
                        "SELECT name, hidden FROM pragma_table_xinfo(?)", (name,)
                    )
                    if not hidden and not SENSITIVE.search(c) and len(c) <= 120
                ]
                if cols:
                    self.columns[name] = cols
                if len(self.columns) >= 128:
                    break
            db.set_progress_handler(None, 0)
            self.db = db
        except BaseException:
            db.close()
            raise

    def close(self):
        self.db.close()

    def _authorize(self, action, table, col, schema, via):
        if via is not None:
            return sqlite3.SQLITE_DENY
        if action == sqlite3.SQLITE_SELECT:
            return sqlite3.SQLITE_OK
        if (
            action == sqlite3.SQLITE_READ
            and table in self.columns
            and (
                (schema in ("main", None) and col == "")
                or (schema == "main" and col in self.columns[table])
            )
        ):
            return sqlite3.SQLITE_OK
        if action == sqlite3.SQLITE_FUNCTION and (col or "").lower() in {
            "count",
            "sum",
            "min",
            "max",
            "avg",
            "total",
            "length",
            "round",
            "coalesce",
            "lower",
            "upper",
            "like",
            "instr",
            "substr",
        }:
            return sqlite3.SQLITE_OK
        return sqlite3.SQLITE_DENY

    def select(self, sql, args=(), limit=50):
        # Authorizer checks the compiled statement and every table/column read.
        # A separate connection holds only the explicitly imported snapshot.
        db = self.db
        end = time.monotonic() + 1.5
        db.set_progress_handler(lambda: int(time.monotonic() >= end), 1000)
        db.set_authorizer(self._authorize)
        try:
            cur = db.execute(sql, args)
            names = [col[0][:120] for col in cur.description]
            if len(names) > 64:
                raise Reject("最多显示 64 列")
            rows, size, more = [], 0, False
            for row in cur:
                row = list(map(render_cell, row))
                size += len(json.dumps(row, ensure_ascii=False).encode())
                if len(rows) == limit or size > 160000:
                    more = True
                    break
                rows.append(row)
            if more and not rows:
                raise Reject("单行数据过大，请减少列数")
            return dict(columns=names, rows=rows, more=more)
        finally:
            db.set_authorizer(None)
            db.set_progress_handler(None, 0)

    def page(self, table, offset=0, limit=30, order="", descending=False, search=""):
        if table not in self.columns or type(descending) is not bool:
            raise Reject("数据表不可用")
        numeric(limit, 1, 50)
        numeric(offset, 0, 1000000)
        cols = self.columns[table]
        sql = "SELECT " + ",".join(map(quote, cols)) + " FROM " + quote(table)
        args = []
        if text(search, 128):
            sql += " WHERE " + " OR ".join(
                f"instr(lower(substr(CAST({quote(c)} AS TEXT),1,512)),lower(?))>0"
                for c in cols
            )
            args.extend([search] * len(cols))
        if order:
            if order not in cols:
                raise Reject("排序列不可用")
            sql += " ORDER BY " + quote(order) + (" DESC" if descending else " ASC")
        return self.select(sql + " LIMIT ? OFFSET ?", [*args, limit + 1, offset], limit)


def spec(name, description, fields, required):
    return dict(
        name=name,
        description=description,
        inputSchema=dict(
            type="object",
            properties=fields,
            required=required,
            additionalProperties=False,
        ),
        annotations=dict(readOnlyHint=True, destructiveHint=False),
    )


class Studio:
    def __init__(
        self,
        duration,
        snapshot=None,
        share=False,
        *,
        workspace=None,
        docker=False,
        endpoint=None,
        relay=None,
        config_files=(),
    ):
        self.deadline = time.monotonic() + duration
        self.admin = secrets.token_urlsafe(32)
        self.peer = secrets.token_urlsafe(32)
        self.lock = threading.Lock()
        self.sessions = {}
        self.events = deque(maxlen=50)
        self.snapshot = snapshot
        self.share = bool(share and snapshot)
        self.tools = [
            spec(
                "code_diagnostics",
                "检查语法、合并标记和可能的敏感行，不运行代码",
                {
                    "language": {"type": "string", "enum": ["python", "json", "toml"]},
                    "source": {"type": "string", "maxLength": MAX_TEXT},
                },
                ["language", "source"],
            )
        ]
        if self.share:
            self.tools.extend(
                [
                    spec("db_catalog", "查看已授权快照的普通表及可见列", {}, []),
                    spec(
                        "db_rows",
                        "分页读取快照中的可见列",
                        {
                            "table": {"type": "string"},
                            "offset": {"type": "integer", "minimum": 0},
                            "limit": {"type": "integer", "minimum": 1, "maximum": 50},
                        },
                        ["table"],
                    ),
                ]
            )

        self.clients = {
            "initial": dict(
                label="启动密钥",
                tools=[t["name"] for t in self.tools],
                expires=self.deadline,
                token=self.peer,
            )
        }
        self.config_files = tuple(config_files)
        valid(len(self.config_files) <= 8, "最多指定八个客户端配置文件")
        self.data = DataSources()
        self.docker = DockerPool() if docker else None
        self.root = secure_root(workspace) if workspace else None
        self.queue = Transfers(self.root, self.deadline) if self.root else None
        # Operational summaries require a dedicated grant. They never disclose
        # paths, IDs, database rows, endpoints, download URLs, logs or credentials.
        if self.queue:
            self.tools.append(
                spec("transfer_summary", "查看传输状态计数和累计字节，不含路径", {}, [])
            )
            self.tools.append(
                spec(
                    "pickup_summary", "查看有效分享及待审批数量，不含名称和链接", {}, []
                )
            )
        if self.docker:
            self.tools.append(
                spec("sandbox_summary", "查看当前沙箱数量和隔离状态，不含日志", {}, [])
            )
        try:
            self.pickup = (
                Pickup(self.root, self.deadline, endpoint) if self.root else None
            )
            self.sender = None
            if relay:
                from cet_bridge import Sender

                self.sender = Sender(self.pickup, *relay)
        except Exception:
            if getattr(self, "pickup", None):
                self.pickup.close()
            if self.queue:
                self.queue.close()
            raise

    def identify(self, bearer):
        now = time.monotonic()
        if not isinstance(bearer, str) or not bearer.isascii():
            return None
        for ident, item in self.clients.items():
            if item["expires"] > now and hmac.compare_digest(
                bearer, "Bearer " + item["token"]
            ):
                return ident
        return None

    def clients_view(self):
        now = time.monotonic()
        return [
            dict(
                id=key,
                label=c["label"],
                tools=c["tools"],
                seconds=int(c["expires"] - now),
                sessions=sum(
                    owner == key and now - seen < 600
                    for owner, seen in self.sessions.values()
                ),
            )
            for key, c in self.clients.items()
            if c["expires"] > now
        ]

    def issue(self, label, tools, minutes):
        now = time.monotonic()
        self.clients = {k: v for k, v in self.clients.items() if v["expires"] > now}
        string(label, 50)
        number(minutes, 1, 480)
        allowed = {t["name"] for t in self.tools}
        valid(
            isinstance(tools, list) and tools and set(tools) <= allowed,
            "请指定已开放的工具",
        )
        valid(len(self.clients_view()) < 16, "同时最多 16 个客户端")
        ident = secrets.token_hex(8)
        token = secrets.token_urlsafe(32)
        self.clients[ident] = dict(
            label=label,
            tools=sorted(set(tools)),
            token=token,
            expires=min(self.deadline, time.monotonic() + minutes * 60),
        )
        self.events.appendleft([time.strftime("%H:%M:%S"), "签发 · " + label, False])
        return dict(id=ident, token=token)

    def revoke(self, id):
        item = self.clients.pop(id, None)
        valid(item, "此客户端已撤销")
        self.events.appendleft(
            [time.strftime("%H:%M:%S"), "撤销 · " + item["label"], False]
        )
        self.sessions = {k: v for k, v in self.sessions.items() if v[0] != id}
        if id == "initial":
            self.peer = ""
        return self.clients_view()

    def discover(self):
        addresses = set()
        skipped = 0
        for source in self.config_files:
            try:
                file = Path(source)
                valid(normal(file).st_size <= 524288)
                with file.open("rb") as handle:
                    payload = handle.read(524289)
                valid(len(payload) <= 524288)
                data = json.loads(payload)
                servers = data.get("mcpServers", data.get("servers", {}))
                valid(isinstance(servers, dict))
                for spec in servers.values():
                    if (
                        not isinstance(spec, dict)
                        or spec.get("disabled")
                        or spec.get("command")
                    ):
                        continue
                    url = spec.get("url")
                    if not isinstance(url, str):
                        continue
                    match = re.fullmatch(
                        r"http://(?:127[.]0[.]0[.]1|localhost):([1-9][0-9]{0,4})/mcp",
                        url,
                    )
                    if match and int(match[1]) <= 65535:
                        addresses.add("http://127.0.0.1:" + match[1] + "/mcp")
            except (OSError, ValueError, TypeError, AttributeError, RecursionError):
                skipped += 1
        return dict(
            addresses=sorted(addresses)[:64],
            configured=len(self.config_files),
            skipped=skipped,
        )

    def managed(self, op, args):
        if not isinstance(args, dict):
            raise Problem("请求格式错误")
        if op == "discover":
            return self.discover()
        if op == "features":
            return dict(
                bridge=self.sender.online if self.sender else None,
                transfer=bool(self.queue),
                docker=bool(self.docker),
                pickup=bool(self.pickup),
                files=local_files(self.root),
                relay=self.pickup.origin if self.pickup else None,
            )
        operations = {
            "data_list": self.data.list,
            "data_attach": self.data.attach,
            "data_page": self.data.page,
            "data_remove": self.data.remove,
        }
        if self.queue:
            operations.update(
                transfer_list=self.queue.status,
                transfer_probe=probe,
                transfer_config=self.queue.configure,
                transfer_add=self.queue.add,
                transfer_change=self.queue.change,
            )
        if self.pickup:
            operations.update(
                pickup_list=self.pickup.status,
                pickup_new=self.pickup.publish,
                pickup_decide=self.pickup.decide,
            )
        if self.docker:
            operations.update(
                docker_list=self.docker.snapshot,
                docker_launch=self.docker.launch,
                docker_change=self.docker.change,
            )
        valid(op in operations, "此功能未启用，请检查启动选项")
        try:
            return operations[op](**args)
        except Problem:
            raise
        except ImportError:
            raise Problem("缺少可选驱动，请安装工作台依赖") from None
        except Exception:
            raise Problem(
                "未完成操作，请核对服务状态、地址、账号、证书或文件权限"
            ) from None

    def close(self):
        with self.lock:
            if getattr(self, "_shutdown", False):
                return
            self._shutdown = True
            self.deadline = 0
            self.clients.clear()
            self.sessions.clear()
            if self.snapshot:
                self.snapshot.close()
                self.snapshot = None
        self.data.close()
        if self.pickup:
            self.pickup.close()
        if self.sender:
            self.sender.close()
        if self.queue:
            self.queue.close()
        if self.docker:
            self.docker.close()

    def status(self):
        return dict(
            seconds=max(0, int(self.deadline - time.monotonic())),
            shared=self.share,
            tables=self.snapshot.columns if self.snapshot else {},
            tools=[t["name"] for t in self.tools],
            events=list(self.events),
        )

    def load(self, data):
        if self.share:
            raise Reject("已分享的快照无法替换，请重启工作台")
        replacement = Snapshot(data)
        if self.snapshot:
            self.snapshot.close()
        self.snapshot = replacement
        return self.status()

    def action(self, op, args, peer=False):
        if not isinstance(args, dict):
            raise Reject("参数格式有误")
        if peer:
            schema = next(
                (t["inputSchema"] for t in self.tools if t["name"] == op), None
            )
            if (
                not schema
                or set(args) - set(schema["properties"])
                or set(schema["required"]) - set(args)
            ):
                raise Reject("工具未授权或参数无效")
        if not peer and op in ("clients", "issue", "revoke"):
            return {
                "clients": self.clients_view,
                "issue": self.issue,
                "revoke": self.revoke,
            }[op](**args)
        if op == "status" and not peer:
            return self.status()
        if op == "code_diagnostics":
            return diagnose(**args)
        if op == "transfer_summary" and self.queue:
            jobs = self.queue.status()["jobs"]
            states = {
                k: sum(j["state"] == k for j in jobs)
                for k in (
                    "queued",
                    "running",
                    "paused",
                    "error",
                    "done",
                    "cancelled",
                    "committing",
                )
            }
            return {"states": states, "bytes": sum(int(j["done"]) for j in jobs)}
        if op == "pickup_summary" and self.pickup:
            rows = self.pickup.status()["items"]
            return dict(
                active=len(rows),
                pending=sum(v["pending"] and not v["approved"] for v in rows),
            )
        if op == "sandbox_summary" and self.docker:
            return self.docker.summary()
        if not self.snapshot:
            raise Reject("请先载入 SQLite 快照")
        if op == "db_catalog":
            return self.snapshot.columns
        if op == "db_rows":
            return self.snapshot.page(**args)
        if op == "select" and not peer:
            sql = text(args.get("sql"), 4096).strip()
            if not re.match(r"(?i)^select\b", sql):
                raise Reject("仅接受一条 SELECT 查询")
            return self.snapshot.select(sql)
        raise Reject("未提供此功能")

    def rpc(self, msg, sid, owner="initial"):
        method, ident = msg.get("method"), msg.get("id")
        if (
            msg.get("jsonrpc") != "2.0"
            or not isinstance(method, str)
            or type(ident) not in (int, str, type(None))
        ):
            return 400, {}, None
        reply = dict(jsonrpc="2.0", id=ident)
        now = time.monotonic()
        self.sessions = {
            s: pair
            for s, pair in self.sessions.items()
            if now - pair[1] < 600
            and pair[0] in self.clients
            and self.clients[pair[0]]["expires"] > now
        }
        info = self.clients.get(owner)
        if not info or info["expires"] <= now:
            return 401, {}, None
        visible = [t for t in self.tools if t["name"] in info["tools"]]
        if method == "initialize":
            if sid or ident is None or len(self.sessions) >= 32:
                return 400, {}, None
            key = secrets.token_urlsafe(32)
            self.sessions[key] = (owner, now)
            reply["result"] = dict(
                protocolVersion="2025-06-18",
                capabilities={"tools": {}},
                serverInfo={"name": "CET Studio", "version": "1"},
            )
            return 200, reply, key
        if sid not in self.sessions or self.sessions[sid][0] != owner:
            return 404, {}, None
        self.sessions[sid] = (owner, now)
        if method == "notifications/initialized" and ident is None:
            return 202, None, None
        if ident is None:
            return 400, {}, None
        if method == "ping":
            reply["result"] = {}
        elif method == "tools/list":
            reply["result"] = {"tools": visible}
        elif method == "tools/call":
            params = msg.get("params")
            name = params.get("name") if isinstance(params, dict) else None
            known = any(t["name"] == name for t in visible)
            try:
                if not known:
                    raise Reject("未授权")
                data = self.action(name, params.get("arguments", {}), peer=True)
                payload, failed = (
                    json.dumps(data, ensure_ascii=False, allow_nan=False),
                    False,
                )
            except (ValueError, TypeError, sqlite3.Error, RecursionError):
                payload, failed = "参数无效、数据不可用或未授权", True
            self.events.appendleft(
                [
                    time.strftime("%H:%M:%S"),
                    info["label"] + " · " + (name if known else "未授权工具"),
                    failed,
                ]
            )
            reply["result"] = dict(
                content=[dict(type="text", text=payload)], isError=failed
            )
        else:
            reply["error"] = dict(code=-32601, message="未提供此方法")
        return 200, reply, None


class LocalServer(ThreadingHTTPServer):
    daemon_threads = False
    block_on_close = True
    allow_reuse_address = False

    def __init__(self, studio):
        self.studio = studio
        self.html = Path(__file__).with_name("studio.html").read_bytes()
        self.slots = threading.BoundedSemaphore(8)
        super().__init__(("127.0.0.1", 0), Handler)
        self.origin = f"http://127.0.0.1:{self.server_port}"

    def process_request(self, request, client_address):
        if not self.slots.acquire(False):
            self.shutdown_request(request)
            return
        request.settimeout(6)
        try:
            super().process_request(request, client_address)
        except BaseException:
            self.slots.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.slots.release()

    def handle_error(self, request, client_address):
        # Never print request state or exception payloads containing input data.
        pass


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, code, value=None, session=None):
        is_html = isinstance(value, bytes)
        data = (
            value
            if is_html
            else (
                b""
                if value is None
                else json.dumps(value, allow_nan=False).encode("ascii")
            )
        )
        self.send_response(code)
        self.send_header(
            "Content-Type",
            ("text/html" if is_html else "application/json") + "; charset=utf-8",
        )
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'none'; "
            "style-src 'unsafe-inline'; script-src 'unsafe-inline'; "
            "img-src 'self' blob:; connect-src 'self'; frame-ancestors 'none'; "
            "base-uri 'none'; form-action 'none'",
        )
        if session is not None:
            self.send_header("Mcp-Session-Id", session)
        self.end_headers()
        if data:
            self.wfile.write(data)

    def read_chunks(self, cap):
        # Dart's streaming HTTP client omits Content-Length. Accept only the
        # minimal unambiguous framing used by CET. No trailers or extensions.
        buf = bytearray()
        for _ in range(1024):
            line = self.rfile.readline(12)
            if not re.fullmatch(rb"[0-9a-fA-F]{1,8}\r\n", line):
                raise Reject("分段请求格式有误")
            n = int(line, 16)
            if n + len(buf) > cap:
                raise Reject("请求超出上限")
            chunk = self.rfile.read(n)
            if len(chunk) != n or self.rfile.read(2) != b"\r\n":
                raise Reject("请求数据不完整")
            if not n:
                return buf
            buf.extend(chunk)
        raise Reject("请求分段过多")

    def dispatch(self):
        studio = self.server.studio
        origin = self.server.origin
        h = self.headers
        if (
            h.get_all("Host", []) != [origin[7:]]
            or h.get_all("Origin", [origin]) != [origin]
            or h.get("Sec-Fetch-Site", "none") not in ("none", "same-origin")
        ):
            return self.send(403)
        if time.monotonic() >= studio.deadline:
            return self.send(410)
        if self.command == "GET" and self.path == "/":
            return self.send(200, self.server.html)
        if self.path not in ("/mcp", "/api", "/snapshot") or self.command == "GET":
            return self.send(404)
        peer = self.path == "/mcp"
        bearer = h.get("Authorization")
        if len(h.get_all("Authorization", [])) != 1 or not bearer.isascii():
            return self.send(401)
        with studio.lock:
            owner = studio.identify(bearer) if peer else None
        if (peer and owner is None) or (
            not peer and not hmac.compare_digest(bearer, "Bearer " + studio.admin)
        ):
            return self.send(401)
        sid = h.get("Mcp-Session-Id")
        if self.command == "DELETE":
            with studio.lock:
                ok = (
                    peer and sid in studio.sessions and studio.sessions[sid][0] == owner
                )
                if ok:
                    studio.sessions.pop(sid)
            return self.send(204 if ok else 404)
        binary = self.path == "/snapshot"
        mime = "application/octet-stream" if binary else "application/json"
        if h.get_content_type() != mime:
            return self.send(415)
        cap = LIMIT if binary else 512 * 1024
        if "Transfer-Encoding" in h:
            if (
                not peer
                or "Content-Length" in h
                or len(h.get_all("Transfer-Encoding")) != 1
                or h["Transfer-Encoding"].lower() != "chunked"
            ):
                return self.send(400)
            data = self.read_chunks(cap)
        else:
            if len(h.get_all("Content-Length", [])) != 1 or not re.fullmatch(
                "[0-9]{1,9}", h["Content-Length"]
            ):
                return self.send(400)
            n = int(h["Content-Length"])
            if n > cap:
                return self.send(413)
            data = self.rfile.read(n)
            if len(data) != n:
                return self.send(400)
        if self.path == "/api":
            obj = json.loads(data.decode("utf-8"))
            if not isinstance(obj, dict):
                return self.send(400)
            op = obj.get("op")
            if isinstance(op, str) and (
                op in ("features", "discover")
                or op.startswith(("transfer_", "data_", "docker_", "pickup_"))
            ):
                if time.monotonic() >= studio.deadline:
                    return self.send(410)
                result = studio.managed(op, obj.get("args", {}))
                if time.monotonic() >= studio.deadline:
                    return self.send(410)
                return self.send(200, result)
        with studio.lock:
            if time.monotonic() >= studio.deadline:
                return self.send(410)
            if binary:
                result = (200, studio.load(data))
            else:
                msg = json.loads(data.decode("utf-8"))
                if not isinstance(msg, dict):
                    return self.send(400)
                if peer:
                    result = studio.rpc(msg, sid, owner)
                else:
                    result = (200, studio.action(msg.get("op"), msg.get("args", {})))
            if time.monotonic() >= studio.deadline:
                return self.send(410)
        self.send(*result)

    def do_POST(self):
        try:
            self.dispatch()
        except (Reject, Problem) as exc:
            self.send(400, {"error": str(exc)})
        except (ValueError, TypeError, sqlite3.Error, RecursionError, OverflowError):
            self.send(400, {"error": "请核对格式、列名和读取权限，或缩小查询范围"})

    do_GET = do_DELETE = do_POST


def main():
    parser = argparse.ArgumentParser(description="CET 本机工作台")
    parser.add_argument("--database", type=Path, help="仅载入指定的非 WAL 数据库快照")
    parser.add_argument(
        "--share-rows", action="store_true", help="允许工具密钥读取快照的普通表与可见列"
    )
    parser.add_argument("--minutes", type=int, default=30)
    parser.add_argument("--workspace", type=Path, help="启用指定目录内的传输和受控取件")
    parser.add_argument(
        "--docker", action="store_true", help="启用本机 Docker 视图和隔离沙箱"
    )
    parser.add_argument(
        "--public-origin", help="独立取件监听器的 HTTPS 来源，不包含路径"
    )
    parser.add_argument("--bind", default="127.0.0.1")
    parser.add_argument("--port", default=8443, type=int)
    parser.add_argument("--cert")
    parser.add_argument("--key")
    parser.add_argument("--relay-origin", help="自管中继的 HTTPS 来源")
    parser.add_argument("--relay-token-file", type=Path)
    parser.add_argument("--relay-ca", type=Path)
    parser.add_argument(
        "--tool-config",
        type=Path,
        action="append",
        default=[],
        help="定期读取指定的客户端配置，可重复",
    )
    parser.add_argument(
        "--open-browser",
        action="store_true",
        help="启动后打开本机管理页，不在网址放入密钥",
    )
    options = parser.parse_args()
    relay = None
    if options.relay_origin or options.relay_token_file or options.relay_ca:
        if (
            not options.workspace
            or not (options.relay_origin and options.relay_token_file)
            or options.public_origin
        ):
            parser.error(
                "中继连接需要独立目录、HTTPS 地址和中继凭据，不可与直连监听共用"
            )
        relay = (options.relay_origin, options.relay_token_file, options.relay_ca)
    endpoint = None
    if (
        options.public_origin
        or options.cert
        or options.key
        or options.bind != "127.0.0.1"
    ):
        if not (
            options.workspace and options.public_origin and options.cert and options.key
        ):
            parser.error("外部取件需要独立目录、HTTPS 来源、证书和私钥")
        endpoint = (
            options.bind,
            options.port,
            options.public_origin,
            options.cert,
            options.key,
        )
    if options.share_rows and not options.database:
        parser.error("--share-rows 需要明确指定 --database")
    if not 1 <= options.minutes <= 480:
        parser.error("有效期为 1 到 480 分钟")
    snapshot = None
    if options.database:
        path = options.database
        if (
            not path.is_file()
            or path.is_symlink()
            or path.stat().st_size > LIMIT
            or any(Path(str(path) + ext).exists() for ext in ("-wal", "-journal"))
        ):
            parser.error("请提供独立快照，不支持链接或活动数据库")
        try:
            with path.open("rb") as f:
                snapshot = Snapshot(f.read(LIMIT + 1))
        except (ValueError, OSError, sqlite3.Error):
            parser.error(
                "无法载入快照。请提供有效、非 WAL 的 SQLite 文件，最多 64 MiB。"
            )
    with closing(
        Studio(
            options.minutes * 60,
            snapshot,
            options.share_rows,
            workspace=options.workspace,
            docker=options.docker,
            endpoint=endpoint,
            relay=relay,
            config_files=options.tool_config,
        )
    ) as studio:
        with LocalServer(studio) as server:
            if options.open_browser:
                import webbrowser

                threading.Timer(
                    0.3, lambda: webbrowser.open(server.origin + "/")
                ).start()
            print(
                f"浏览器  {server.origin}/\n管理密钥  {studio.admin}\n"
                f"CET 上游  {server.origin}/mcp\n工具密钥  {studio.peer}\n"
                f"数据库分享  {'已开启，普通表可见列可读' if studio.share else '关闭'}\n"
                f"{options.minutes} 分钟后关闭。按 Ctrl+C 提前结束。请勿分享密钥或终端截图。",
                flush=True,
            )
            server.timeout = 0.5
            try:
                while time.monotonic() < studio.deadline:
                    server.handle_request()
            except KeyboardInterrupt:
                studio.deadline = 0


if __name__ == "__main__":
    main()
