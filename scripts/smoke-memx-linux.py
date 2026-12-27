#!/usr/bin/env python3
"""The host as owner, a Linux container as lender (see scripts/memx-linux-lender.sh).

Stores a file on the Linux lender, reads it back (sha256), reports throughput, then restarts the
lender process inside the container and reads the same file again, which only works because the
lender keeps its blocks on disk. This crosses a real kernel and a virtual NIC, but it is one
physical machine: it says nothing about the bandwidth or latency of a real LAN.

  scripts/memx-linux-lender.sh start "$(cat /tmp/linux-owner/owner.pub)"
  python3 scripts/smoke-memx-linux.py
"""
import hashlib, json, os, secrets, shutil, subprocess, sys, tempfile, time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
CET = REPO / 'target' / 'release' / 'cet'
OUT = Path(os.environ.get('OUT', '/tmp/cet-memx-linux'))
IDENTITY = Path(os.environ.get('OWNER_KEY', '/tmp/linux-owner/owner.key'))
NAME = 'cet-memx-lender'
SIZE_MIB = int(os.environ.get('SIZE_MIB', '64'))


def wait_until(test, seconds):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if test():
            return True
        time.sleep(2)
    return test()


def memx(address, *args, ok=True):
    p = subprocess.run([str(CET), 'memx', '--identity', str(IDENTITY), '--memx-key', str(OUT / 'owner.mk'),
                        '--lender', str(address), *map(str, args)], capture_output=True, text=True, timeout=900)
    if ok and p.returncode:
        raise RuntimeError((p.stderr or p.stdout).strip())
    return p


def main():
    assert CET.exists(), 'build first: cargo build --release -p cet'
    assert wait_until(lambda: (OUT / 'ready').exists(), 3600), 'the Linux lender did not become ready'
    print('[linux] Linux test run:')
    print('\n'.join('   ' + l for l in (OUT / 'tests.log').read_text().splitlines()))
    address = OUT / 'mesh-address.json'
    print('[linux] lender address:', json.dumps(json.loads(address.read_text()))[:160])
    stat = json.loads(memx(address, 'stat').stdout)
    assert stat[0]['ok'], stat
    print(f'[linux] reachable; quota {stat[0]["quota"] >> 20} MiB')

    work = Path(tempfile.mkdtemp(prefix='cet-memx-linux-'))
    try:
        payload = work / 'payload.bin'
        payload.write_bytes(secrets.token_bytes(SIZE_MIB * 1024 * 1024))
        digest = hashlib.sha256(payload.read_bytes()).hexdigest()
        refs = work / 'refs.json'

        t = time.monotonic(); memx(address, 'put', payload, '--refs', refs); put_s = time.monotonic() - t
        back = work / 'back.bin'
        t = time.monotonic(); memx(address, 'get', '--refs', refs, back); get_s = time.monotonic() - t
        assert hashlib.sha256(back.read_bytes()).hexdigest() == digest, 'read-back differs'
        print(f'[linux] {SIZE_MIB} MiB stored in {put_s:.1f}s and read back in {get_s:.1f}s (sha256 matches); '
              f'includes process start and key setup, so the pure transfer is faster')

        # Restart the lender inside the container: blocks must still be there (they are on disk).
        subprocess.run(['docker', 'exec', NAME, 'pkill', '-x', 'cetd'], check=True)
        time.sleep(2)
        owner_pub = subprocess.check_output(['docker', 'exec', NAME, 'printenv', 'OWNER'], text=True).strip()
        subprocess.run(['docker', 'exec', '-d', NAME, 'sh', '-c',
                        f'rm -f /data/mesh-address.json; exec /target/release/cetd --data-dir /data --listen 127.0.0.1:0 '
                        f'--gateway-listen 127.0.0.1:0 --tick-ms 250 --mesh --allow-peer {owner_pub} '
                        f'--memx-lend-mb 4096 --memx-lend-dir /data/blocks >/out/cetd2.log 2>&1'], check=True)
        assert wait_until(lambda: subprocess.run(['docker', 'exec', NAME, 'test', '-f', '/data/mesh-address.json']).returncode == 0, 60)
        new_address = work / 'mesh-address-2.json'
        new_address.write_text(subprocess.check_output(['docker', 'exec', NAME, 'cat', '/data/mesh-address.json'], text=True))
        again = work / 'again.bin'
        memx(new_address, 'get', '--refs', refs, again)
        assert hashlib.sha256(again.read_bytes()).hexdigest() == digest, 'differs after the Linux lender restarted'
        print('[linux] the lender process restarted in the container; the file read back identical from disk')
        print('[linux] delete:', memx(new_address, 'delete', '--refs', refs).stdout.strip())
        return 0
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (RuntimeError, AssertionError, subprocess.SubprocessError) as e:
        print(f'FAIL: {e}', file=sys.stderr)
        sys.exit(1)
