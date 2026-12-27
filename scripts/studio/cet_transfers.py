"""Persistent, credential-free transfer journal and bounded SFTP workers."""

import base64
import hashlib
import hmac
import json
import os
from pathlib import Path, PurePosixPath
import re
import secrets
import socket
import stat
import threading
import time
from contextlib import contextmanager


class Problem(ValueError):
    pass


def valid(ok, reason="参数无效"):
    if not ok:
        raise Problem(reason)


def string(value, maximum=256, empty=False):
    valid(
        isinstance(value, str)
        and (empty or bool(value.strip()))
        and len(value) <= maximum
        and all(ord(c) >= 32 for c in value)
    )
    return value


def number(value, low, high):
    valid(type(value) is int and low <= value <= high)
    return value


def basename(value):
    string(value, 180)
    valid(
        not value.startswith(".")
        and not re.search(r'[\\/:*?"<>|]', value)
        and not value.endswith((" ", "."))
        and not re.search(r"^(con|prn|aux|nul|com\d|lpt\d)(\.|$)", value, re.I),
        "只接受工作目录中的普通文件名",
    )
    return value


def normal(path):
    info = path.lstat()
    valid(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, "不支持链接或特殊文件")
    return info


def local_files(root):
    if root is None:
        return []
    files = []
    for p in root.iterdir():
        try:
            files.append(dict(name=basename(p.name), size=normal(p).st_size))
        except (OSError, ValueError):
            continue
        if len(files) == 500:
            break
    return sorted(files, key=lambda row: row["name"].casefold())


def secure_root(path):
    path = Path(path).absolute()
    valid(not path.is_symlink() and path.is_dir(), "请选择独立目录")
    path = path.resolve()
    valid(
        path.parent != path and path != Path.home().resolve(), "请勿使用根目录或主目录"
    )
    return path


def checked_endpoint(host, port):
    string(host)
    valid(
        bool(re.fullmatch(r"[a-zA-Z0-9._:-]+", host)) and not host.startswith("-"),
        "主机格式无效",
    )
    return host, number(port, 1, 65535)


@contextmanager
def transport(host, port):
    import paramiko

    client = paramiko.Transport(
        socket.create_connection(checked_endpoint(host, port), timeout=6)
    )
    try:
        client.banner_timeout = client.auth_timeout = 10
        client.start_client(timeout=10)
        key = client.get_remote_server_key()
        fp = (
            base64.b64encode(hashlib.sha256(key.asbytes()).digest())
            .decode()
            .rstrip("=")
        )
        yield client, "SHA256:" + fp
    finally:
        client.close()


def probe(host, port):
    with transport(host, port) as (_, fingerprint):
        return {"fingerprint": fingerprint}


class Stopped(Exception):
    pass


class Transfers:
    """One dispatcher per workspace. Jobs wait for fresh authentication after restart."""

    def __init__(self, root, deadline):
        self.root = secure_root(root)
        self.cache = self.root / ".cet-queue"
        self.cache.mkdir(mode=0o700, exist_ok=True)
        valid(not self.cache.is_symlink() and self.cache.is_dir(), "传输缓存不可用")
        for entry in (self.cache / "owner.lock", self.cache / "jobs.json"):
            if os.path.lexists(entry):
                normal(entry)
        if os.name == "posix":
            info = self.cache.stat()
            valid(
                info.st_uid == os.getuid() and info.st_mode & 0o077 == 0,
                "传输缓存必须是本人的私有目录",
            )
        self.lock_file = (self.cache / "owner.lock").open("a+b")
        try:
            if os.name == "nt":
                import msvcrt

                self.lock_file.seek(0)
                msvcrt.locking(self.lock_file.fileno(), msvcrt.LK_NBLCK, 1)
            else:
                import fcntl

                fcntl.flock(self.lock_file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            self.lock_file.close()
            raise Problem("该目录已有工作台在运行") from None
        self.file = self.cache / "jobs.json"
        self.deadline = deadline
        self.limit, self.kib = 2, 0
        self.cond = threading.Condition()
        self.jobs, self.keys, self.active = {}, {}, {}
        self.closed = False
        if self.file.exists():
            try:
                valid(normal(self.file).st_size < 1024 * 1024)
                data = json.loads(self.file.read_text(encoding="utf-8"))
                self.limit, self.kib = (
                    number(data["limit"], 1, 4),
                    number(data["kib"], 0, 102400),
                )
                for row in data["jobs"]:
                    self._validate(row)
                    valid(re.fullmatch("[a-f0-9]{32}", row["id"]))
                    number(row["size"], 0, 64 * 1024**3)
                    number(row["done"], 0, row["size"])
                    valid(
                        row["state"]
                        in (
                            "queued",
                            "paused",
                            "running",
                            "error",
                            "done",
                            "cancelled",
                            "committing",
                        )
                    )
                    if row["state"] not in ("done", "cancelled"):
                        row.update(
                            state="paused", note="请核对目的地并重新认证", speed=0
                        )
                    self.jobs[row["id"]] = row
            except (OSError, KeyError, TypeError, ValueError):
                self.lock_file.close()
                raise Problem("任务记录异常，已保留原文件") from None
        self.thread = threading.Thread(target=self._schedule, daemon=True)
        self.thread.start()

    @staticmethod
    def _validate(row):
        checked_endpoint(row["host"], row["port"])
        valid(row["direction"] in ("up", "down"))
        basename(row["local"])
        string(row["user"], 80)
        valid(
            re.fullmatch(r"SHA256:[a-zA-Z0-9+/]{43}", row["fingerprint"]),
            "请先核对主机指纹",
        )
        remote = string(row["remote"], 1024)
        valid(
            remote.startswith("/")
            and "//" not in remote
            and not remote.endswith("/")
            and ".." not in PurePosixPath(remote).parts
            and "\\" not in remote,
            "需要远端文件绝对路径",
        )

    def _save(self):
        temp = self.cache / (secrets.token_hex(8) + ".tmp")
        try:
            with temp.open("x", encoding="utf-8") as out:
                json.dump(
                    dict(jobs=list(self.jobs.values()), limit=self.limit, kib=self.kib),
                    out,
                    ensure_ascii=False,
                )
                out.flush()
                os.fsync(out.fileno())
            temp.replace(self.file)
        finally:
            temp.unlink(missing_ok=True)

    def status(self):
        with self.cond:
            return dict(
                limit=self.limit,
                kib=self.kib,
                active=len(self.active),
                jobs=[dict(v) for v in reversed(self.jobs.values())],
            )

    def configure(self, limit, kib):
        with self.cond:
            self.limit, self.kib = number(limit, 1, 4), number(kib, 0, 102400)
            self._save()
            self.cond.notify_all()
        return self.status()

    def add(self, direction, host, port, user, fingerprint, remote, local, password):
        row = dict(
            id=secrets.token_hex(16),
            direction=direction,
            host=host,
            port=port,
            user=user,
            fingerprint=fingerprint,
            remote=remote,
            local=local,
            state="queued",
            speed=0,
            size=0,
            done=0,
            note="等待传输",
            sha="",
            stamp=None,
        )
        self._validate(row)
        string(password, 1024)
        if direction == "up":
            normal(self.root / local)
        else:
            valid(not os.path.lexists(self.root / local), "本机已有同名文件")
        with self.cond:
            valid(len(self.jobs) < 128, "请清理已结束的记录")
            for other in self.jobs.values():
                if (
                    other["state"] in ("done", "cancelled")
                    or other["direction"] != direction
                ):
                    continue
                keys = (
                    ("local",)
                    if direction == "down"
                    else ("host", "port", "user", "remote")
                )
                valid(any(row[k] != other[k] for k in keys), "此目标已有任务")
            self.jobs[row["id"]] = row
            self.keys[row["id"]] = password
            self._save()
            self.cond.notify_all()
        return {"id": row["id"]}

    def change(self, id, action, password=""):
        with self.cond:
            row = self.jobs.get(id)
            valid(row is not None, "任务不存在")
            if action == "resume":
                valid(
                    row["state"] in ("paused", "error") and id not in self.active,
                    "任务仍在收尾",
                )
                self.keys[id] = string(password, 1024)
                row.update(state="queued", note="等待恢复", speed=0)
            elif action in ("pause", "cancel"):
                valid(
                    row["state"] not in ("done", "cancelled", "committing"),
                    "任务已结束或正在发布",
                )
                self.keys.pop(id, None)
                row.update(
                    state="paused" if action == "pause" else "cancelled",
                    speed=0,
                    note="已暂停" if action == "pause" else "已取消",
                )
                if action == "cancel":
                    if row["direction"] == "up":
                        row["note"] = "远端若有残片，请核对后删除 .cet-" + id + ".part"
                    elif id not in self.active:
                        (self.cache / (id + ".part")).unlink(missing_ok=True)
            elif action == "forget":
                valid(id not in self.active and row["state"] in ("done", "cancelled"))
                self.jobs.pop(id)
            else:
                raise Problem("未知任务操作")
            self._save()
            self.cond.notify_all()
        return self.status()

    def _schedule(self):
        with self.cond:
            while not self.closed and time.monotonic() < self.deadline:
                for id, row in self.jobs.items():
                    if len(self.active) >= self.limit:
                        break
                    if row["state"] != "queued" or id in self.active:
                        continue
                    row.update(state="running", note="正在核对主机与文件")
                    worker = threading.Thread(
                        target=self._worker, args=(row, self.keys.pop(id)), daemon=True
                    )
                    self.active[id] = worker
                    worker.start()
                self.cond.wait(0.4)

    def _worker(self, row, password):
        id = row["id"]
        try:
            with transport(row["host"], row["port"]) as (client, fingerprint):
                valid(
                    hmac.compare_digest(fingerprint, row["fingerprint"]),
                    "主机指纹变化，已停止认证",
                )
                self._check(row)
                client.auth_password(row["user"], password, fallback=False)
                password = None
                with client.open_sftp_client() as sftp:
                    sftp.get_channel().settimeout(12)
                    self._copy(sftp, row)
        except Stopped:
            pass
        except Exception as error:
            with self.cond:
                if row["state"] in ("running", "committing"):
                    row.update(
                        state="error",
                        note=str(error)
                        if isinstance(error, Problem)
                        else "连接、认证或文件操作失败，可检查后重试",
                    )
        finally:
            with self.cond:
                if row["state"] == "cancelled" and row["direction"] == "down":
                    (self.cache / (id + ".part")).unlink(missing_ok=True)
                row["speed"] = 0
                self.active.pop(id, None)
                self._save()
                self.cond.notify_all()

    def _check(self, row):
        if (
            self.closed
            or time.monotonic() >= self.deadline
            or row["state"] != "running"
        ):
            raise Stopped()

    def _throttle(self, row, n):
        remaining = n
        with self.cond:
            while remaining > 0 and self.kib:
                self._check(row)
                rate = self.kib * 1024
                interval = min(0.15, remaining / rate)
                now = time.monotonic()
                self.cond.wait(interval)
                remaining -= (time.monotonic() - now) * rate
            self._check(row)

    def _copy(self, sftp, row):
        up = row["direction"] == "up"
        local, remote = self.root / row["local"], row["remote"]

        def source_stat():
            obj = normal(local) if up else sftp.lstat(remote)
            valid(stat.S_ISREG(obj.st_mode), "仅支持普通文件")
            return [obj.st_size, obj.st_mtime_ns if up else obj.st_mtime]

        def absent(path):
            try:
                sftp.lstat(path)
            except FileNotFoundError:
                return
            raise Problem("远端已有同名文件")

        original = source_stat()
        size = original[0]
        valid(0 <= size <= 64 * 1024**3, "单个文件最大 64 GiB")
        valid(
            not row["stamp"] or row["stamp"] == original,
            "源文件已变化，请取消并新建任务",
        )
        with self.cond:
            self._check(row)
            row.update(size=size, stamp=original)
            self._save()
        if up:
            absent(remote)
            partial = str(
                PurePosixPath(remote).with_name(".cet-" + row["id"] + ".part")
            )
            try:
                obj = sftp.lstat(partial)
                valid(stat.S_ISREG(obj.st_mode), "远端残片类型异常")
                offset, mode = obj.st_size, "r+b"
            except FileNotFoundError:
                offset, mode = 0, "x+b"
            source, target = lambda: local.open("rb"), lambda: sftp.open(partial, mode)
        else:
            valid(not os.path.lexists(local), "本机已有同名文件")
            partial = self.cache / (row["id"] + ".part")
            offset = normal(partial).st_size if partial.exists() else 0
            mode = "r+b" if partial.exists() else "x+b"
            source, target = lambda: sftp.open(remote, "rb"), lambda: partial.open(mode)
        valid(0 <= offset <= size, "残片长度异常")
        digest = hashlib.sha256()
        with source() as src, target() as dst:
            if up:
                valid(
                    os.path.samestat(os.fstat(src.fileno()), normal(local)),
                    "源文件已变化",
                )
            else:
                valid(
                    os.path.samestat(os.fstat(dst.fileno()), normal(partial)),
                    "本机残片已变化",
                )
            if up and mode.startswith("x"):
                dst.chmod(0o600)
            row["note"] = "核对已有内容" if offset else "传输中"
            pos = 0
            while pos < offset:
                self._check(row)
                data = src.read(min(65536, offset - pos))
                valid(data and data == dst.read(len(data)), "残片与源文件不同，已停止")
                digest.update(data)
                pos += len(data)
            row.update(done=pos, note="传输中")
            last, previous = time.monotonic(), pos
            while pos < size:
                self._check(row)
                data = src.read(min(65536, size - pos))
                valid(data, "源文件提前结束")
                self._throttle(row, len(data))
                dst.write(data)
                digest.update(data)
                pos += len(data)
                row["done"] = pos
                if time.monotonic() - last >= 0.4:
                    row["speed"] = int((pos - previous) / (time.monotonic() - last))
                    last, previous = time.monotonic(), pos
            dst.flush()
            dst.seek(0)
            row["note"] = "核对 SHA-256"
            got = hashlib.sha256()
            left = size
            while left:
                self._check(row)
                part = dst.read(min(65536, left))
                valid(part, "目标文件长度不足")
                got.update(part)
                left -= len(part)
            valid(
                not dst.read(1) and got.digest() == digest.digest(), "写入内容校验失败"
            )
            if not up:
                os.fsync(dst.fileno())
        valid(source_stat() == original, "传输时源文件发生变化")
        with self.cond:
            self._check(row)
            row["state"] = "committing"
        if up:
            absent(remote)
            sftp.rename(partial, remote)
        else:
            os.link(partial, local)
            partial.unlink()
        row.update(state="done", sha=digest.hexdigest(), note="摘要一致")

    def close(self):
        with self.cond:
            self.closed = True
            self.keys.clear()
            for row in self.jobs.values():
                if row["state"] in ("running", "queued"):
                    row.update(state="paused", note="下次启动后重新认证")
            self.cond.notify_all()
            workers = list(self.active.values())
        self.thread.join()
        for worker in workers:
            worker.join()
        self._save()
        self.lock_file.close()
