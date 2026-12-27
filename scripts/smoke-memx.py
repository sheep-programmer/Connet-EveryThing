#!/usr/bin/env python3
"""Lending memory over real QUIC between separate cetd processes.

Two lender daemons pair with one owner. The owner stores a file as encrypted blocks with two
replicas, one lender is stopped, and the file still reads back identical. A write beyond the
lender's quota is refused and leaves no blocks behind. Deleting removes every copy.

Build first: cargo build -p cet -p cetd. macOS and Linux (no GUI needed).
"""
import hashlib
import json
import os
import secrets
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
SUFFIX = '.exe' if os.name == 'nt' else ''
CET = REPO / 'target' / 'debug' / ('cet' + SUFFIX)
DAEMON = REPO / 'target' / 'debug' / ('cetd' + SUFFIX)
QUOTA_MB = 16


def wait_until(test, seconds=20):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if test():
            return True
        time.sleep(0.25)
    return test()


def memx(owner, *args, expect_ok=True):
    process = subprocess.run([str(CET), 'memx', *map(str, owner), *map(str, args)],
                             capture_output=True, text=True, timeout=180)
    if expect_ok and process.returncode:
        raise RuntimeError(f'memx {args}: {(process.stderr or process.stdout).strip()}')
    return process


def main():
    for binary in (CET, DAEMON):
        if not binary.exists():
            raise SystemExit(f'build first: cargo build -p cet -p cetd ({binary})')
    root = Path(tempfile.mkdtemp(prefix='cet-memx-'))
    daemons = []
    try:
        owner_key = root / 'owner.key'
        owner_public = subprocess.check_output([str(CET), 'keygen', str(owner_key)], text=True).strip()
        memx_key = root / 'owner-memx.key'

        lenders = []
        for name in ('lender-a', 'lender-b'):
            data = root / name
            daemon = subprocess.Popen(
                [str(DAEMON), '--data-dir', str(data), '--listen', '127.0.0.1:0', '--gateway-listen', '127.0.0.1:0', '--tick-ms', '250',
                 '--mesh', '--allow-peer', owner_public, '--memx-lend-mb', str(QUOTA_MB)],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            daemons.append(daemon)
            address = data / 'mesh-address.json'
            assert wait_until(address.exists), f'{name} did not start'
            lenders.append((daemon, address))
        print(f'[memx] two lenders up, each lending {QUOTA_MB} MiB to the owner')

        owner = ['--identity', str(owner_key), '--memx-key', str(memx_key)]
        lender_args = [x for _, address in lenders for x in ('--lender', str(address))]

        # 1. A 10 MiB file, two replicas, read back identical.
        payload = root / 'payload.bin'
        marker = b'MEMX-PLAINTEXT-' + secrets.token_hex(8).encode()
        payload.write_bytes(marker + secrets.token_bytes(10 * 1024 * 1024))
        digest = hashlib.sha256(payload.read_bytes()).hexdigest()
        refs = root / 'refs.json'
        put = json.loads(memx(owner, *lender_args, 'put', payload, '--refs', refs, '--replicas', '2').stdout)
        assert put['blocks'] == 3, put
        blocks = json.loads(refs.read_text())
        assert all(len(b['holders']) == 2 for b in blocks), blocks
        print(f'[memx] stored {put["bytes"]} bytes as {put["blocks"]} encrypted blocks, 2 copies each')

        # 2. Stop one lender: the copies on the other are enough.
        lenders[0][0].terminate()
        lenders[0][0].wait(timeout=10)
        back = root / 'back.bin'
        memx(owner, *lender_args, 'get', '--refs', refs, back)
        assert hashlib.sha256(back.read_bytes()).hexdigest() == digest, 'read-back differs'
        print('[memx] one lender stopped; the file still reads back identical (sha256 matches)')

        # 3. Over the quota: refused, and nothing is left behind on the lender that is up.
        before = json.loads(memx(owner, *lender_args, 'stat').stdout)
        big = root / 'big.bin'
        big.write_bytes(secrets.token_bytes((QUOTA_MB + 4) * 1024 * 1024))
        over = memx(owner, *lender_args, 'put', big, '--refs', root / 'big-refs.json', expect_ok=False)
        assert over.returncode != 0 and '超出借出额度' in (over.stdout + over.stderr), over.stderr
        after = json.loads(memx(owner, *lender_args, 'stat').stdout)
        assert [s['used'] for s in before] == [s['used'] for s in after], (before, after)
        print('[memx] write beyond the quota refused; the partial upload was removed again')

        # 4. Delete removes every remaining copy.
        removed = json.loads(memx(owner, *lender_args, 'delete', '--refs', refs).stdout)
        assert removed['deleted_copies'] == 3, removed
        print(f'[memx] delete confirmed {removed["deleted_copies"]} copies')
        return 0
    finally:
        for daemon in daemons:
            if daemon.poll() is None:
                daemon.terminate()
                daemon.wait(timeout=10)
        shutil.rmtree(root, ignore_errors=True)


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (RuntimeError, AssertionError) as error:
        print(f'FAIL: {error}', file=sys.stderr)
        sys.exit(1)
