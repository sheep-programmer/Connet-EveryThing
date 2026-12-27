"""SFTP transfer queue integration with fresh, temporary hosts and subprocesses."""

import asyncio
import asyncssh
import secrets
import sys
from pathlib import Path
import http.client
from urllib.parse import urlsplit
import os, contextlib, json, signal, subprocess, time, hashlib, tempfile

cfg = {"password": secrets.token_urlsafe(24)}


class Fixture(asyncssh.SSHServer):
    def begin_auth(self, user):
        return True

    def password_auth_supported(self):
        return True

    def validate_password(self, user, password):
        return user == "fixture" and password == cfg["password"]


@contextlib.contextmanager
def service(folder):
    prog = Path(__file__).resolve().parents[1] / "studio/cet_studio.py"
    p = subprocess.Popen(
        [
            sys.executable,
            "-I",
            "-B",
            str(prog),
            "--workspace",
            str(folder),
            "--minutes",
            "2",
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        cwd=folder,
        env={**os.environ, "PYTHONUNBUFFERED": "1"},
    )
    try:
        url = p.stdout.readline().strip().split()[-1]
        key = p.stdout.readline().strip().split()[-1]
        assert url.startswith("http://127.0.0.1:")

        def api(op, **args):
            with contextlib.closing(
                http.client.HTTPConnection("127.0.0.1", urlsplit(url).port, timeout=15)
            ) as c:
                c.request(
                    "POST",
                    "/api",
                    json.dumps(dict(op=op, args=args)),
                    {
                        "Authorization": "Bearer " + key,
                        "Content-Type": "application/json",
                    },
                )
                r = c.getresponse()
                obj = json.loads(r.read())
                if r.status != 200:
                    raise RuntimeError(obj.get("error"))
                return obj

        assert api("features")["transfer"]
        yield api
    finally:
        if p.poll() is None:
            p.send_signal(signal.SIGINT)
        assert p.wait(timeout=16) == 0


def until(api, pred):
    for _ in range(160):
        job = api("transfer_list")["jobs"][0]
        assert job["state"] != "error", job["note"]
        if pred(job):
            return job
        time.sleep(0.1)
    raise RuntimeError("timeout")


def exercise():
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp)
        src = root / "src.bin"
        src.write_bytes(os.urandom(512 * 1024 + 49))
        name = "qa-" + os.urandom(8).hex() + ".bin"
        digest = hashlib.sha256(src.read_bytes()).hexdigest()
        for direction, local in [("up", "src.bin"), ("down", "copied.bin")]:
            with service(root) as api:
                fp = api("transfer_probe", host="127.0.0.1", port=cfg["ssh"])[
                    "fingerprint"
                ]
                api("transfer_config", limit=2, kib=128)
                id = api(
                    "transfer_add",
                    direction=direction,
                    user="fixture",
                    local=local,
                    remote="/" + name,
                    password=cfg["password"],
                    fingerprint=fp,
                    host="127.0.0.1",
                    port=cfg["ssh"],
                )["id"]
                offset = until(api, lambda row: row["done"] >= 65536)["done"]
            assert cfg["password"] not in (root / ".cet-queue/jobs.json").read_text()
            with service(root) as api:
                job = api("transfer_list")["jobs"][0]
                assert job["state"] == "paused" and job["done"] == offset
                api("transfer_config", limit=2, kib=0)
                api("transfer_change", action="resume", id=id, password=cfg["password"])
                done = until(api, lambda row: row["state"] == "done")
                assert done["sha"] == digest
                print(
                    "PASS process restart",
                    direction,
                    offset,
                    "SHA-256 verified",
                    flush=True,
                )
        assert (root / "copied.bin").read_bytes() == src.read_bytes()


async def main():
    with tempfile.TemporaryDirectory(prefix="cet-test-ssh-") as tree:
        listener = await asyncssh.listen(
            "127.0.0.1",
            0,
            server_factory=Fixture,
            server_host_keys=[asyncssh.generate_private_key("ssh-ed25519")],
            sftp_factory=lambda ch: asyncssh.SFTPServer(ch, chroot=tree),
        )
        try:
            cfg["ssh"] = listener.get_port()
            await asyncio.wait_for(asyncio.to_thread(exercise), 80)
        finally:
            listener.close()
            await listener.wait_closed()


if __name__ == "__main__":
    asyncio.run(main())
