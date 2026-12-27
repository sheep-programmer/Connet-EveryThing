#!/usr/bin/env python3
"""Run the Flutter SSH checks against disposable loopback fixtures (requires AsyncSSH)."""
import argparse
from contextlib import ExitStack
import asyncio
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import asyncssh

PROJECT = Path(__file__).resolve().parents[2]


async def fixture(directory):
    allowed = set()
    address = "127.0.0.1"
    identity = asyncssh.read_public_key(directory / "identity.pub")

    class Server(asyncssh.SSHServer):
        def begin_auth(self, username):
            return True

        def password_auth_supported(self):
            return True

        def public_key_auth_supported(self):
            return True

        def validate_public_key(self, username, key):
            return username == "client" and key == identity

        def validate_password(self, username, password):
            return username == "client" and password == "fixture"

        def connection_requested(self, host, port, orig_host, orig_port):
            return host == address and port in allowed

        def server_requested(self, host, port):
            return host in (address, "localhost") and port == 0

    async def shell(process):
        process.stdout.write("CET-LAB READY\n")
        while True:
            try:
                line = await process.stdin.readline()
            except asyncssh.TerminalSizeChanged:
                process.stdout.write("resized\n")
                continue
            if not line or line.strip() == "exit":
                break
            if line.strip() == "media-check":
                chart = "\x1bPq#1;2;20;78;95#2;2;46;94;71"
                for row in range(20):
                    for col in range(20):
                        bar = (col * 7 + 3) % 14 + 3
                        chart += ("#2" if col % 4 == 0 else "#1") + ("!12~" if bar >= 20 - row else "!12?") + "!3?"
                    chart += "-"
                process.stdout.write("CET-LAB  |  PTY traffic sample\n" + chart + "\x1b\\\nGRAPH-OK\n")
            else:
                process.stdout.write("echo-" + line)
        process.exit(0)

    async def echo(reader, writer):
        try:
            while chunk := await reader.read(1024):
                writer.write(chunk)
                await writer.drain()
        finally:
            writer.close()

    async def http_connect(reader, writer):
        """Only accept a CONNECT to the first test socket."""
        try:
            request = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 5)
            if request.split(b"\r\n", 1)[0] != f"CONNECT {address}:{ports[0]} HTTP/1.1".encode():
                return
            upstream, sink = await asyncio.open_connection(address, ports[0])
            writer.write(b"HTTP/1.1 200 OK\r\n\r\n")

            async def copy(src, dst):
                try:
                    while buf := await src.read(65536):
                        dst.write(buf)
                        await dst.drain()
                finally:
                    dst.close()

            await asyncio.gather(copy(reader, sink), copy(upstream, writer))
        finally:
            writer.close()

    tree = directory / "sftp"
    tree.mkdir()
    service = await asyncio.start_server(echo, address, 0)
    echo_port = service.sockets[0].getsockname()[1]
    allowed.add(echo_port)
    servers = []
    ports = []
    for _ in range(2):
        ssh = await asyncssh.listen(
            address, 0, server_factory=Server,
            server_host_keys=[asyncssh.generate_private_key("ssh-ed25519")],
            process_factory=shell,
            sftp_factory=lambda channel: asyncssh.SFTPServer(channel, chroot=str(tree)),
        )
        servers.append(ssh)
        allowed.add(ssh.get_port())
        ports.append(ssh.get_port())
    proxy = await asyncio.start_server(http_connect, address, 0)
    (directory / "proxy-port").write_text(str(proxy.sockets[0].getsockname()[1]))
    (directory / "ports.json").write_text(json.dumps([*ports, echo_port]))
    return [service, proxy, *servers]


async def run(directory, args):
    env = dict(os.environ, CET_TERMINAL_LAB=str(directory))
    env.pop("SSH_AGENT_PID", None)
    env.pop("SSH_AUTH_SOCK", None)
    key = str(directory / "identity")
    subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "test-key", "-f", key], check=True)
    ask = directory / "askpass"
    ask.write_text("#!/bin/sh\necho test-key\n")
    ask.chmod(0o700)
    agent_socket = directory / "test-agent"
    agent = subprocess.Popen(
        ["ssh-agent", "-D", "-a", str(agent_socket)],
        env=env, stdout=subprocess.DEVNULL,
    )
    servers = []
    try:
        for _ in range(100):
            if agent_socket.exists():
                break
            await asyncio.sleep(0.03)
        env["SSH_AUTH_SOCK"] = str(agent_socket)
        subprocess.run(
            ["ssh-add", "-q", key], check=True, stdin=subprocess.DEVNULL,
            env=dict(env, SSH_ASKPASS=str(ask), SSH_ASKPASS_REQUIRE="force", DISPLAY=":0"),
        )
        servers = await fixture(directory)
        jobs = [["test/direct_terminal_test.dart", "test/direct_ui_test.dart"]]
        if args.full:
            jobs = [["-j", "3"]]
        if args.mac:
            library = PROJECT / "target/release/libcet_ffi.dylib"
            if not library.exists():
                raise RuntimeError("Build cet-ffi --release before running --mac")
            jobs.append(["-d", "macos", "integration_test/direct_ssh_test.dart",
                         f"--dart-define=CET_SSH_LAB={directory}",
                         f"--dart-define=CET_TEST_FFI={library}"])
        if args.mobile_device:
            port = json.loads((directory / "ports.json").read_text())[0]
            jobs.append(["-d", args.mobile_device, "integration_test/direct_ssh_test.dart",
                         f"--dart-define=CET_SSH_LAB_PORT={port}"])
        if args.native_only:
            jobs = jobs[1:]
        for index, job in enumerate(jobs):
            if index:
                # Each GUI run gets a clean fixture tree, independent of the
                # number of files made by SSH unit tests. Only lab files move.
                tree = directory / "sftp"
                tree.rename(directory / f"finished-sftp-{index}")
                tree.mkdir()
            if args.mobile_device and args.mobile_device in job:
                (directory / "sftp/demo.txt").write_text("CET SFTP round trip\n")
                if args.android_emulator:
                    sample = directory / "sftp/transfer-lab.bin"
                    with sample.open("wb") as stream:
                        stream.seek(8 * 1024 * 1024)
                        stream.write(b"CET Android SFTP")
                    expected = hashlib.sha256(sample.read_bytes()).hexdigest()
                    job.append(f"--dart-define=CET_SSH_DOWNLOAD_SHA={expected}")
            child = await asyncio.create_subprocess_exec(
                "flutter", "test", "--no-pub", "-r", "expanded", *job,
                cwd=PROJECT / "app", env=env,
            )
            if await child.wait():
                return 1
        if args.captures and args.mac:
            args.captures.mkdir(parents=True, exist_ok=True)
            for png in directory.glob("*.png"):
                shutil.copyfile(png, args.captures / png.name)
        return 0
    finally:
        for server in servers:
            server.close()
        agent.terminate()
        agent.wait(timeout=6)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--full", action="store_true")
    parser.add_argument("--native-only", action="store_true",
                        help="Run only the requested native integration suite")
    parser.add_argument("--mac", action="store_true")
    parser.add_argument("--captures", type=Path)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--ios", action="store_true", help="Create a disposable iOS simulator")
    group.add_argument("--android-emulator", metavar="SERIAL", help="Empty Android test AVD serial")
    args = parser.parse_args()
    if args.native_only and (args.full or not (args.mac or args.ios or args.android_emulator)):
        parser.error("--native-only needs a native platform and cannot be combined with --full")
    with ExitStack() as stack:
        args.mobile_device = None
        if args.ios:
            from verify_ios_mesh import fresh_simulator
            args.mobile_device = stack.enter_context(fresh_simulator("com.apple.CoreSimulator.SimDeviceType.iPhone-17"))
        if args.android_emulator:
            serial = args.android_emulator
            if not serial.startswith("emulator-") or not serial[9:].isdigit():
                parser.error("Specify an Android emulator serial")
            installed = subprocess.check_output(["adb", "-s", serial, "shell", "pm", "list", "packages",
                                                 "dev.cet.cet_app"], text=True, timeout=20)
            if "package:dev.cet.cet_app" in installed:
                parser.error("Use a disposable emulator without an existing CET installation")
            args.mobile_device = serial
        temp = stack.enter_context(tempfile.TemporaryDirectory(prefix="cet-ssh-"))
        sys.exit(asyncio.run(run(Path(temp), args)))
