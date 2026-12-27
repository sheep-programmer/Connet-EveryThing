"""CET personal Docker pool. No shell arguments or mounts from HTTP requests."""

import json
import os
import re
import secrets
import shutil
import subprocess
from threading import Lock
from collections import deque
from cet_transfers import valid, number, Problem


class DockerPool:
    def __init__(self):
        self.owner = secrets.token_hex(12)
        self.label = "dev.cet.studio=" + self.owner
        self.lock = Lock()
        self.history = {}
        self.ids = set()
        self.events = deque(maxlen=60)
        self.socket = None
        self.closed = False
        self.last_summary = {"count": 0, "isolated": 0, "paused": 0, "sampled": False}

    def summary(self):
        return dict(self.last_summary)

    def _call(self, *args):
        binary = shutil.which("docker")
        valid(binary, "没有找到 Docker 命令")
        if not self.socket:
            endpoint = subprocess.run(
                [
                    binary,
                    "context",
                    "inspect",
                    "--format",
                    "{{.Endpoints.docker.Host}}",
                ],
                capture_output=True,
                timeout=6,
                check=True,
                text=True,
            ).stdout.strip()
            valid(
                endpoint.startswith(("unix:///", "npipe:////./pipe/")),
                "只支持本机 Docker 套接字",
            )
            self.socket = endpoint
        env = {k: v for k, v in os.environ.items() if not k.startswith("DOCKER_")}
        result = subprocess.run(
            [binary, "-H", self.socket, *args],
            timeout=12,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            env=env,
        )
        valid(result.returncode == 0, "Docker 操作失败，请核对引擎和实例状态")
        return result.stdout[: 512 * 1024].decode("utf-8", "replace").strip()

    def _managed(self):
        return {
            k
            for k in self._call(
                "ps", "-aq", "--no-trunc", "--filter", "label=" + self.label
            ).splitlines()
            if re.fullmatch("[a-f0-9]{64}", k)
        } & self.ids

    def launch(self, count=1, large=False):
        number(count, 1, 4)
        valid(type(large) is bool)
        with self.lock:
            valid(not self.closed)
            valid(len(self._managed()) + count <= 6, "本次工作台最多 6 个沙箱")
            image = self._call("image", "inspect", "alpine:3.22", "--format", "{{.Id}}")
            valid(
                re.fullmatch("sha256:[a-f0-9]{64}", image), "请先在本机准备 alpine:3.22"
            )
            made = []
            try:
                for _ in range(count):
                    name = "cet-lab-" + secrets.token_hex(4)
                    ident = self._call(
                        "run",
                        "-d",
                        "--rm",
                        "--pull",
                        "never",
                        "--name",
                        name,
                        "--label",
                        self.label,
                        "--network",
                        "none",
                        "--read-only",
                        "--cap-drop",
                        "ALL",
                        "--security-opt",
                        "no-new-privileges",
                        "--user",
                        "65534:65534",
                        "--memory",
                        "256m" if large else "64m",
                        "--cpus",
                        "1" if large else "0.5",
                        "--pids-limit",
                        "32",
                        "--tmpfs",
                        "/work:rw,noexec,nosuid,nodev,size=16m,mode=1777",
                        "--workdir",
                        "/work",
                        "--entrypoint",
                        "/bin/sh",
                        image,
                        "-c",
                        "echo 'CET isolated worker ready'; id; echo 'network=none  rootfs=read-only  ttl=900s'; exec sleep 900",
                    )
                    valid(re.fullmatch("[a-f0-9]{64}", ident))
                    made.append(ident)
                    self.ids.add(ident)
                    self.events.appendleft("启动 " + name)
            except Exception:
                for ident in made:
                    try:
                        self._call("stop", "-t", "1", ident)
                    except Exception:
                        pass
                raise
        return self.snapshot()

    def change(self, id, action):
        with self.lock:
            valid(
                not self.closed and id in self._managed(),
                "实例不在本次工作台的管理范围",
            )
            if action == "logs":
                return {"output": self._call("logs", "--tail", "32", id)[:8192]}
            valid(action in ("stop", "pause", "unpause"))
            if action == "stop":
                self._call("stop", "-t", "2", id)
            else:
                self._call(action, id)
            self.events.appendleft(action + " " + id[:12])
        return self.snapshot()

    def snapshot(self):
        with self.lock:
            valid(not self.closed)
            ids = sorted(self._managed())
            images = self._call(
                "image", "ls", "--format", "{{.Repository}}:{{.Tag}}    {{.Size}}"
            ).splitlines()[:80]
            networks = self._call(
                "network", "ls", "--format", "{{.Name}}    {{.Driver}}"
            ).splitlines()[:80]
            volumes = self._call(
                "volume", "ls", "--format", "{{.Name}}    {{.Driver}}"
            ).splitlines()[:80]
            rows = []
            if ids:
                metrics = {}
                for line in self._call(
                    "stats", "--no-stream", "--no-trunc", "--format", "{{json .}}", *ids
                ).splitlines():
                    entry = json.loads(line)
                    metrics[entry["ID"]] = entry
                for item in json.loads(self._call("inspect", *ids)):
                    id = item["Id"]
                    host = item["HostConfig"]
                    safe = (
                        host["NetworkMode"] == "none"
                        and host["ReadonlyRootfs"]
                        and not host["Privileged"]
                        and not host["Binds"]
                        and "ALL" in (host["CapDrop"] or [])
                        and item["Config"]["User"] == "65534:65534"
                    )
                    values = metrics.get(id, metrics.get(id[:12], {}))
                    points = self.history.setdefault(id, deque(maxlen=48))

                    def pct(key):
                        try:
                            return min(100, max(0, float(values[key].strip("%"))))
                        except (ValueError, KeyError):
                            return 0

                    points.append([pct("CPUPerc"), pct("MemPerc")])
                    rows.append(
                        dict(
                            id=id,
                            name=item["Name"].lstrip("/"),
                            status=item["State"]["Status"],
                            isolated=safe,
                            history=list(points),
                            cpu=host["NanoCpus"] / 1e9,
                            mem=host["Memory"] // 1048576,
                            used=values.get("MemUsage", "—"),
                            pids=values.get("PIDs", "—"),
                        )
                    )
            self.last_summary = dict(
                count=len(rows),
                isolated=sum(r["isolated"] for r in rows),
                paused=sum(r["status"] == "paused" for r in rows),
                sampled=True,
            )
            return dict(
                images=images,
                volumes=volumes,
                networks=networks,
                rows=rows,
                events=list(self.events),
            )

    def close(self):
        with self.lock:
            self.closed = True
            if self.ids:
                try:
                    ids = self._managed()
                    if ids:
                        self._call("stop", "-t", "2", *ids)
                except (OSError, Problem, subprocess.SubprocessError):
                    pass
