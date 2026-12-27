"""Read-only connectors. Connections and credentials are confined to this process."""

from contextlib import closing, contextmanager
import re
import secrets
from threading import RLock

from cet_transfers import Problem, checked_endpoint, number, string, valid

_HIDDEN = re.compile(
    r"pass(word|wd|phrase)?|private.?key|api.?key|auth|session|token|credential|"
    r"secret|cookie|密钥|密码|口令|令牌",
    re.I,
)


def cell(value):
    if value is None or isinstance(value, bool):
        return value
    if isinstance(value, bytes):
        try:
            value = value.decode("utf-8")
        except UnicodeError:
            return "〔二进制〕"
    text = str(value)[:512]
    if _HIDDEN.search(text) or re.search(
        r"\b(Bearer +|sk-|ghp_|glpat-|AKIA)|BEGIN .*KEY", text
    ):
        return "〔已隐藏〕"
    return text


def safeid(value):
    return (
        isinstance(value, str)
        and bool(re.fullmatch(r"[\w -]{1,100}", value))
        and not _HIDDEN.search(value)
    )


class DataSources:
    def __init__(self):
        self.entries = {}
        self.lock = RLock()

    def list(self):
        with self.lock:
            return [
                dict(id=key, engine=c["engine"], label=c["label"], tables=c["tables"])
                for key, c in self.entries.items()
            ]

    def attach(self, engine, host, port, user, password, database, tls=True):
        checked_endpoint(host, port)
        valid(engine in ("postgres", "mysql", "redis") and type(tls) is bool)
        valid(
            tls or host in ("127.0.0.1", "::1"),
            "远端连接必须使用校验证书的 TLS 或本地 SSH 转发",
        )
        string(user, 100, True)
        string(password, 1024, True)
        string(database, 100)
        valid(re.fullmatch(r"[\w.-]+", database), "数据库名称无效")
        if engine == "redis":
            valid(
                database.isascii() and database.isdigit() and int(database) <= 255,
                "Redis 数据库需填写编号",
            )
        elif not user:
            raise Problem("需要输入数据库用户名")
        cfg = dict(
            engine=engine,
            host=host,
            port=port,
            user=user,
            password=password,
            db=database,
            tls=tls,
            label=f"{host}:{port} / {database}",
        )
        with self.connection(cfg) as db:
            if engine == "redis":
                db.ping()
                tables = {"keys": ["键名", "类型", "剩余秒数", "值预览"]}
            else:
                schema = "public" if engine == "postgres" else database
                with db.cursor() as cur:
                    cur.execute(
                        """SELECT c.table_name,c.column_name FROM information_schema.columns c
                      JOIN information_schema.tables t ON c.table_schema=t.table_schema
                      AND c.table_name=t.table_name WHERE c.table_schema=%s
                      AND t.table_type='BASE TABLE' ORDER BY c.table_name,c.ordinal_position LIMIT 4096""",
                        (schema,),
                    )
                    tables = {}
                    for table, col in cur.fetchall():
                        if (
                            safeid(table)
                            and safeid(col)
                            and (len(tables) < 120 or table in tables)
                        ):
                            cols = tables.setdefault(table, [])
                            if len(cols) < 32:
                                cols.append(col)
        cfg["tables"] = tables
        key = secrets.token_hex(12)
        with self.lock:
            valid(len(self.entries) < 5, "最多同时登记 5 个数据源")
            self.entries[key] = cfg
        return dict(id=key, items=self.list())

    @contextmanager
    def connection(self, c):
        common = dict(host=c["host"], port=c["port"], password=c["password"])
        if c["engine"] == "redis":
            import redis

            with closing(
                redis.Redis(
                    **common,
                    username=c["user"] or None,
                    db=int(c["db"]),
                    ssl=c["tls"],
                    socket_timeout=4,
                    socket_connect_timeout=4,
                    retry_on_timeout=False,
                )
            ) as db:
                yield db
            return
        if c["engine"] == "mysql":
            import pymysql
            import ssl

            db = pymysql.connect(
                **common,
                user=c["user"],
                database=c["db"],
                connect_timeout=5,
                read_timeout=6,
                write_timeout=4,
                local_infile=False,
                ssl=ssl.create_default_context() if c["tls"] else None,
            )
            with closing(db):
                if c["tls"]:
                    valid(isinstance(db._sock, ssl.SSLSocket), "服务器未启用 TLS")
                with db.cursor() as cur:
                    cur.execute("START TRANSACTION READ ONLY")
                yield db
            return
        import psycopg

        db = psycopg.connect(
            **common,
            user=c["user"],
            dbname=c["db"],
            connect_timeout=5,
            sslmode="verify-full" if c["tls"] else "disable",
            **({"sslrootcert": "system"} if c["tls"] else {}),
            options="-c statement_timeout=5000 -c default_transaction_read_only=on",
        )
        with closing(db):
            db.read_only = True
            yield db

    def remove(self, id):
        with self.lock:
            self.entries.pop(id, None)
        return self.list()

    def close(self):
        with self.lock:
            self.entries.clear()

    def page(self, id, table, offset=0, order="", descending=False, search=""):
        with self.lock:
            c = self.entries.get(id)
        valid(c is not None and table in c["tables"], "请重新选择数据表")
        cols = c["tables"][table]
        string(search, 80, True)
        valid(type(descending) is bool)
        with self.connection(c) as db:
            if c["engine"] == "redis":
                valid(re.fullmatch("[0-9]{1,20}", str(offset)) and int(offset) < 2**64)
                pattern = re.sub(r"([\\*?\[\]])", r"\\\1", search) + "*"
                cursor, keys = db.scan(cursor=int(offset), match=pattern, count=24)
                rows = []
                for key in keys[:80]:
                    if len(key) > 256:
                        continue
                    name = key.decode("utf-8", "replace")
                    if _HIDDEN.search(name):
                        continue
                    kind = db.type(key).decode("ascii")
                    preview = "—"
                    if kind == "string":
                        preview = cell(db.getrange(key, 0, 511))
                    rows.append([name, kind, db.ttl(key), preview])
                result = dict(
                    columns=cols,
                    rows=rows,
                    more=bool(cursor),
                    next=str(cursor),
                    truncated=len(keys) > 80,
                )
            else:
                number(offset, 0, 1000000)
                valid(not order or order in cols, "请选择可见列")
                # Both identifiers and columns must come from the live catalog;
                # values, including filter text, are bound separately.
                quote = '"' if c["engine"] == "postgres" else "`"
                q = lambda x: quote + x + quote
                pg = c["engine"] == "postgres"
                cast = lambda col: (
                    "LEFT(CAST("
                    + q(col)
                    + " AS "
                    + ("TEXT" if pg else "CHAR")
                    + "),512)"
                )
                sql = (
                    "SELECT "
                    + ",".join(map(cast, cols))
                    + " FROM "
                    + ("public." if pg else "")
                    + q(table)
                )
                args = []
                if search:
                    sql += " WHERE " + " OR ".join(
                        (
                            "STRPOS(LOWER(" + cast(col) + "),LOWER(%s))>0"
                            if pg
                            else "INSTR(LOWER(" + cast(col) + "),LOWER(%s))>0"
                        )
                        for col in cols
                    )
                    args.extend([search] * len(cols))
                sql += (
                    " ORDER BY "
                    + q(order or cols[0])
                    + (" DESC" if descending else " ASC")
                    + " LIMIT 21 OFFSET %s"
                )
                args.append(offset)
                with db.cursor() as cur:
                    cur.execute(sql, tuple(args))
                    data = cur.fetchmany(21)
                result = dict(
                    columns=cols,
                    rows=[[cell(v) for v in r] for r in data[:20]],
                    more=len(data) > 20,
                    next=offset + 20,
                )
        with self.lock:
            valid(self.entries.get(id) is c, "此连接已移除")
        return result
