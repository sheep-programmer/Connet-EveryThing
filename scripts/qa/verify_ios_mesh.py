#!/usr/bin/env python3
"""Verify a fresh simulator against a loopback Mac node after build-ios-app.sh simulator."""
import argparse
from contextlib import contextmanager
import json
from pathlib import Path
import re
import signal
import subprocess as sp
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
SIM = ["xcrun", "simctl"]


@contextmanager
def fresh_simulator(model):
    sid = sp.check_output([*SIM, "create", "CETWorkspaceCheck", model], text=True).strip()
    try:
        sp.run([*SIM, "boot", sid], check=True)
        sp.run([*SIM, "bootstatus", sid], check=True, timeout=180)
        yield sid
    finally:
        sp.run([*SIM, "shutdown", sid], check=False)
        sp.run([*SIM, "delete", sid], check=True)


def identity(sid, test):
    deadline = time.monotonic() + 420
    while time.monotonic() < deadline and test.poll() is None:
        result = sp.run([*SIM, "get_app_container", sid, "dev.cet.cetApp", "data"],
                        capture_output=True, text=True, timeout=20)
        if result.returncode == 0:
            tmp = Path(result.stdout.strip()) / "tmp"
            path = tmp / "cet-public"
            if path.is_file():
                value = path.read_text()
                if re.fullmatch("[0-9a-f]{64}", value):
                    path.unlink()
                    return tmp, value
        time.sleep(1)
    raise RuntimeError("Test client did not publish its temporary public key")


def issue(root, tmp, key):
    def call(*arguments):
        result = sp.run([ROOT / "target/debug/cet", "--data-dir", root, *arguments],
                        text=True, capture_output=True, timeout=30)
        if result.returncode or not (value := json.loads(result.stdout))["ok"]:
            raise RuntimeError(f"test host refused {arguments[0]}")
        return value["data"]

    address = root / "mesh-address.json"
    for _ in range(200):
        if address.exists():
            break
        time.sleep(.1)
    server = json.loads(address.read_text())
    port = next(a["Ip"] for a in server["addrs"] if "Ip" in a).rsplit(":", 1)[1]
    server["addrs"] = [{"Ip": "127.0.0.1:" + port}]
    pod = call("approve", call("create-pod", "mobile")["approval_id"])["pod_id"]
    approval = call("invite", "ios-check", "--peer-id", key, "--pod", pod, "--grant-expires-s", "900")
    code = call("approve", approval["approval_id"])["short_code"]
    staged = tmp / "cet-offer.partial"
    staged.write_text(json.dumps({"server": server, "code": code}))
    staged.replace(tmp / "cet-offer.json")


def check(sid, root):
    test = sp.Popen(["flutter", "test", "--no-pub", "-d", sid, "integration_test/ios_mesh_test.dart",
                     "--dart-define=CET_IOS_LAB=true", "-r", "expanded"], cwd=ROOT / "app")
    try:
        tmp, key = identity(sid, test)
        daemon = sp.Popen([ROOT / "target/debug/cetd", "--mesh", "--data-dir", root,
                           "--listen", "127.0.0.1:0", "--gateway-listen", "127.0.0.1:0"],
                          stdout=sp.DEVNULL, stderr=sp.DEVNULL)
        try:
            issue(root, tmp, key)
            if test.wait(timeout=150):
                raise RuntimeError("iOS pairing test failed")
        finally:
            if daemon.poll() is None:
                daemon.send_signal(signal.SIGINT)
                daemon.wait(timeout=25)
    finally:
        if test.poll() is None:
            test.terminate()
            test.wait(timeout=30)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", default="com.apple.CoreSimulator.SimDeviceType.iPhone-17")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="cet-ios-") as folder, fresh_simulator(args.model) as device:
        check(device, Path(folder) / "host")
