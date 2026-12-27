#!/usr/bin/env python3
"""Measures moving a KV cache to a paired lender on this machine.

Starts a lender cetd (a separate process, so its memory does not count against the owner),
pairs the owner with it, and runs the kv_spill_bench example for several cache sizes.
Reports MiB/s for spill and restore and this process's resident memory at each step.

Loopback only: it shows the cost of the code path, not of a real network between machines.
Build first: cargo build --release -p cet -p cetd -p cet-memx --example kv_spill_bench
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
RELEASE = REPO / 'target' / 'release'
CET = RELEASE / 'cet'
DAEMON = RELEASE / 'cetd'
BENCH = RELEASE / 'examples' / 'kv_spill_bench'
SIZES = [128, 512]  # tokens; 512 tokens of this shape is about 128 MiB


def wait_until(test, seconds=30):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if test():
            return True
        time.sleep(0.25)
    return test()


def main():
    for binary in (CET, DAEMON, BENCH):
        if not binary.exists():
            raise SystemExit(f'build first (release): {binary}')
    root = Path(tempfile.mkdtemp(prefix='cet-kv-bench-'))
    daemon = None
    try:
        owner_key = root / 'owner.key'
        owner_public = subprocess.check_output([str(CET), 'keygen', str(owner_key)], text=True).strip()
        lender_dir = root / 'lender'
        daemon = subprocess.Popen(
            [str(DAEMON), '--data-dir', str(lender_dir), '--listen', '127.0.0.1:0',
             '--gateway-listen', '127.0.0.1:0', '--tick-ms', '250', '--mesh',
             '--allow-peer', owner_public, '--memx-lend-mb', '1024'],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        address = lender_dir / 'mesh-address.json'
        assert wait_until(address.exists), 'lender did not start'
        results = []
        for tokens in SIZES:
            process = subprocess.run(
                [str(BENCH), '--identity', str(owner_key), '--lender', str(address),
                 '--tokens', str(tokens)],
                capture_output=True, text=True, timeout=600)
            if process.returncode:
                raise RuntimeError(f'bench failed: {process.stderr.strip()[-600:]}')
            results.append(json.loads(process.stdout.strip().splitlines()[-1]))
            print(json.dumps(results[-1]), flush=True)
        assert all(r['identical'] for r in results), 'restored cache differs from the original'
        return 0
    finally:
        if daemon and daemon.poll() is None:
            daemon.terminate()
            daemon.wait(timeout=10)
        shutil.rmtree(root, ignore_errors=True)


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (RuntimeError, AssertionError, subprocess.TimeoutExpired) as error:
        print(f'FAIL: {error}', file=sys.stderr)
        sys.exit(1)
