#!/usr/bin/env python3
"""A lender that keeps blocks on disk survives a restart.

Stores a file on a lender started with --memx-lend-dir, stops the lender, starts it again on
the same directories, and reads the file back (sha256 must match). A second lender without the
flag loses its blocks on restart, which shows the difference.

Build first: cargo build -p cet -p cetd.
"""
import hashlib, json, os, secrets, shutil, subprocess, sys, tempfile, time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
CET = REPO / 'target' / 'debug' / 'cet'
DAEMON = REPO / 'target' / 'debug' / 'cetd'


def wait_until(test, seconds=30):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if test():
            return True
        time.sleep(0.25)
    return test()


def start(data, owner_public, lend_dir):
    address = data / 'mesh-address.json'
    address.unlink(missing_ok=True)
    args = [str(DAEMON), '--data-dir', str(data), '--listen', '127.0.0.1:0',
            '--gateway-listen', '127.0.0.1:0', '--tick-ms', '250', '--mesh',
            '--allow-peer', owner_public, '--memx-lend-mb', '64']
    if lend_dir:
        args += ['--memx-lend-dir', str(lend_dir)]
    process = subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    assert wait_until(address.exists), 'lender did not start'
    return process


def memx(owner, address, *args, ok=True):
    p = subprocess.run([str(CET), 'memx', *owner, '--lender', str(address), *map(str, args)],
                       capture_output=True, text=True, timeout=120)
    if ok and p.returncode:
        raise RuntimeError((p.stderr or p.stdout).strip())
    return p


def stop(process):
    process.terminate()
    process.wait(timeout=10)


def main():
    root = Path(tempfile.mkdtemp(prefix='cet-memx-persist-'))
    processes = []
    try:
        key = root / 'owner.key'
        public = subprocess.check_output([str(CET), 'keygen', str(key)], text=True).strip()
        owner = ['--identity', str(key), '--memx-key', str(root / 'owner.mk')]
        payload = root / 'payload.bin'
        payload.write_bytes(secrets.token_bytes(6 * 1024 * 1024))
        digest = hashlib.sha256(payload.read_bytes()).hexdigest()

        for name, lend_dir in (('disk', root / 'blocks'), ('memory', None)):
            data = root / name
            lender = start(data, public, lend_dir)
            processes.append(lender)
            refs = root / f'{name}-refs.json'
            memx(owner, data / 'mesh-address.json', 'put', payload, '--refs', refs)
            stop(lender)
            lender = start(data, public, lend_dir)  # same directories, new process
            processes.append(lender)
            back = root / f'{name}-back.bin'
            result = memx(owner, data / 'mesh-address.json', 'get', '--refs', refs, back, ok=False)
            if name == 'disk':
                assert result.returncode == 0, result.stderr
                assert hashlib.sha256(back.read_bytes()).hexdigest() == digest, 'differs after restart'
                print('[persist] disk lender: the file read back identical after a restart')
            else:
                assert result.returncode != 0, 'a memory-only lender should have lost the blocks'
                print('[persist] memory-only lender: the blocks are gone after a restart, as documented')
            stop(lender)
        return 0
    finally:
        for p in processes:
            if p.poll() is None:
                p.terminate()
        shutil.rmtree(root, ignore_errors=True)


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (RuntimeError, AssertionError, subprocess.TimeoutExpired) as e:
        print(f'FAIL: {e}', file=sys.stderr)
        sys.exit(1)
