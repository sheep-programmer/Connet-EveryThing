#!/usr/bin/env python3
"""Prove a killed macOS daemon leaves no running native payload or replayed job."""
import json
import os
from pathlib import Path
import signal
import select
import struct
import subprocess
import sys
import tempfile
import time

from importlib.util import module_from_spec, spec_from_file_location

spec = spec_from_file_location('backend_smoke', Path(__file__).with_name('smoke-backend.py'))
backend = module_from_spec(spec)
spec.loader.exec_module(backend)


def wait_until(test, timeout=8):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if test():
            return
        time.sleep(0.05)
    raise TimeoutError('native crash cleanup did not complete')


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def start(root, log):
    daemon = subprocess.Popen([str(backend.DAEMON), '--data-dir', str(root),
                               '--listen', '127.0.0.1:0', '--tick-ms', '50'],
                              stdout=log, stderr=log)
    backend.wait_for(lambda: json.loads((root / 'daemon.json').read_text())['pid'] == daemon.pid,
                     daemon)
    return daemon


def helper_host():
    """Fresh host fixture; parent deliberately retains a copy of its life writer."""
    import fcntl
    life, report = map(int, sys.argv[2:4])
    info = Path(sys.argv[4])
    copies = [fcntl.fcntl(fd, fcntl.F_DUPFD_CLOEXEC, 10) for fd in (life, report)]
    for source, target in zip(copies, (3, 4)):
        os.dup2(source, target)
    for fd in copies:
        os.close(fd)
    helper = subprocess.Popen([
        str(backend.CET.parent / 'cet-native-helper'), '--cet-supervise-v1', '1', '1048576',
        '(version 1)(allow default)', '/bin/sleep', '30'], pass_fds=(3, 4))
    info.write_text(str(helper.pid), encoding='ascii')
    # Parent owns killing this fixture. The helper has an independent 3s fallback.
    time.sleep(30)


def crash_with_retained_writer(temporary, log):
    life_read, life_write = os.pipe()
    report_read, report_write = os.pipe()
    info = temporary / 'helper.pid'
    host = None
    payload = helper = None
    try:
        host = subprocess.Popen([sys.executable, str(Path(__file__).resolve()), '--helper-host',
            str(life_read), str(report_write), str(info)], pass_fds=(life_read, report_write),
            stdout=log, stderr=log)
        os.close(life_read)
        life_read = None
        os.close(report_write)
        report_write = None
        frame = bytearray()
        deadline = time.monotonic() + 5
        while len(frame) < 8:
            remaining = deadline - time.monotonic()
            assert remaining > 0 and select.select([report_read], [], [], remaining)[0], 'helper report timeout'
            part = os.read(report_read, 8 - len(frame))
            assert part, 'helper report ended early'
            frame.extend(part)
        assert frame[:4] == b'CET1'
        payload = struct.unpack('=i', frame[4:])[0]
        wait_until(lambda: info.exists())
        helper = int(info.read_text())
        assert alive(payload) and alive(helper)
        host.kill()
        host.wait(timeout=5)
        # life_write is intentionally still open in this process. Only the helper's
        # parent-identity check can beat its independent 3-second fallback here.
        wait_until(lambda: not alive(payload) and not alive(helper), timeout=1.5)
        print('PASS: host SIGKILL cleans payload despite an inherited life-pipe writer')
    finally:
        for fd in (life_read, life_write, report_read, report_write):
            if fd is not None:
                os.close(fd)
        if host is not None:
            if host.poll() is None:
                host.kill()
            host.wait(timeout=5)
        if helper is not None:
            wait_until(lambda: not alive(helper), timeout=5)


def main():
    if sys.platform != 'darwin':
        print('SKIP: macOS helper lifecycle test (Linux uses bubblewrap --die-with-parent)')
        return
    with tempfile.TemporaryDirectory(prefix='cet-native-crash-') as temporary:
        root = Path(temporary) / 'state'
        with (Path(temporary) / 'daemon.log').open('w') as log:
            crash_with_retained_writer(Path(temporary), log)
            daemon = start(root, log)
            payload = None
            supervisor = None
            try:
                base = ['--data-dir', root]
                def execute(*args):
                    return backend.execute([*base, *args])['data']
                info = execute('info')
                assert 't2' in info['core']['capabilities']['isolation_tiers'], info['sandbox']
                approval = execute('create-pod', 'lifetime', '--tier', 't2')['approval_id']
                pod = execute('approve', approval)['pod_id']
                # A shell builtin writes both PIDs, then exec preserves the exact
                # payload identity. No unrelated processes are signalled.
                script = 'printf "%s %s" "$$" "$PPID" > payload.pid; exec /bin/sleep 60'
                approval = execute('native-job', pod, '/bin/sh', '--timeout-s', '90',
                                   '--', '-c', script)['approval_id']
                job = execute('approve', approval)['job_id']
                pid_path = root / 'pods' / 'lifetime' / 'payload.pid'
                backend.wait_for(lambda: pid_path.is_file() and len(pid_path.read_text().split()) == 2,
                                 daemon)
                payload, supervisor = map(int, pid_path.read_text().split())
                assert alive(payload) and alive(supervisor)
                assert execute('output', job)['job']['state'] == 'running'
                daemon.kill()
                daemon.wait(timeout=5)
                wait_until(lambda: not alive(payload))
                wait_until(lambda: not alive(supervisor))
                daemon = start(root, log)
                output = execute('output', job)
                assert output['job']['state'] == 'failed', output
                assert output['output']['error'] == 'interrupted_by_restart', output
                original = pid_path.read_text()
                time.sleep(0.3)
                assert pid_path.read_text() == original
                assert not alive(payload)
                assert execute('audit')['verified'] is True
            finally:
                if daemon.poll() is None:
                    daemon.send_signal(signal.SIGINT)
                    daemon.wait(timeout=10)
                # On failure do not kill a potentially reused PID. The helper's
                # independent 92-second deadline is the fallback cleanup bound.
    print('PASS: SIGKILL daemon terminates native payload and helper; restart fails job without replay')


if __name__ == '__main__':
    if len(sys.argv) > 1 and sys.argv[1] == '--helper-host':
        helper_host()
    else:
        main()
