"""Use a disposable CET identity on a running Android emulator or Parallels VM.

Run from the repository root with target/debug/cet and cetd built.
Pass --binary pointing at the matching guest CLI. No application is installed.
"""
import argparse
import base64
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import ipaddress
import json
import os
from pathlib import Path
import secrets
import shutil
import signal
import subprocess
import tempfile
import threading
import time


def command(argv, *, ok=True):
    result = subprocess.run(list(map(str, argv)), capture_output=True,
                            stdin=subprocess.DEVNULL, timeout=150)
    if ok and result.returncode:
        # Do not print complete arguments or stdout, which can contain invitation data.
        raise RuntimeError(f'{argv[0]} failed ({result.returncode}) '
                           + result.stderr.decode(errors='replace')[:300])
    return result


def answer(result):
    response = json.loads(result.stdout)
    if not response['ok']:
        raise RuntimeError(response['error']['code'])
    return response.get('data')


class Guest:
    def __init__(self, config):
        self.android = config.platform == 'android'
        self.host = '10.0.2.2' if self.android else str(config.bridge)
        self.controller = (['adb', '-s', config.device] if self.android
                           else ['prlctl', 'exec', config.device])
        self.prefix = self.controller + (['shell'] if self.android else [])
        self.root = ('/data/local/tmp/' if self.android else 'C:\\Windows\\Temp\\')
        self.root += 'cet-check-' + secrets.token_hex(10)
        self.cli = self.path('cet' if self.android else 'cet.exe')

    def path(self, relative):
        separator = '/' if self.android else '\\'
        return self.root + separator + relative.replace('/', separator)

    def run(self, *args, ok=True):
        return command([*self.prefix, *args], ok=ok)

    @contextmanager
    def workspace(self):
        if self.android:
            self.run('mkdir', '-m', '700', self.root)
        else:
            self.run('cmd.exe', '/c', 'mkdir', self.root)
        try:
            yield
        finally:
            if self.android:
                self.run('rm', '-r', self.root)
            else:
                self.run('cmd.exe', '/c', 'rmdir', '/s', '/q', self.root)

    def put(self, source, destination):
        if self.android:
            command([*self.controller, 'push', source, destination])
            self.run('chmod', '700' if destination == self.cli else '600', destination)
            return
        # Only the guest binary, public address or key-bound ticket travels
        # through the VM bridge. Both private keys remain on their own devices.
        route = '/' + secrets.token_urlsafe(32)

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                if self.path != route:
                    self.send_error(404)
                    return
                self.send_response(200)
                self.send_header('Content-Length', str(source.stat().st_size))
                self.send_header('Cache-Control', 'no-store')
                self.end_headers()
                with source.open('rb') as data:
                    shutil.copyfileobj(data, self.wfile)

            def log_message(self, *args):
                pass

        with ThreadingHTTPServer((self.host, 0), Handler) as server:
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                url = f'http://{self.host}:{server.server_port}{route}'
                self.run('curl.exe', '--noproxy', '*', '-fsS', '--max-time', '35',
                         '-o', destination, url)
            finally:
                server.shutdown()
                thread.join()


def check(guest, binary, root, daemon):
    def mac(*args):
        return answer(command(['target/debug/cet', '--data-dir', root, *args]))

    def approve(*args):
        return mac('approve', mac(*args)['approval_id'])

    address_file = root / 'mesh-address.json'
    deadline = time.monotonic() + 30
    while not address_file.exists():
        if daemon.poll() is not None:
            raise RuntimeError('Host daemon did not start')
        if time.monotonic() > deadline:
            raise TimeoutError('No mesh address from test daemon')
        time.sleep(.1)
    address = json.loads(address_file.read_text())
    port = next(a['Ip'] for a in address['addrs'] if 'Ip' in a).rsplit(':', 1)[1]
    address['addrs'] = [{'Ip': guest.host + ':' + port}]
    guest.put(binary, guest.cli)
    key = guest.path('client.key')
    public = guest.run(guest.cli, 'keygen', key).stdout.decode().strip()
    assert len(public) == 64
    pod = approve('create-pod', 'interop')['pod_id']
    ticket = root / 'invite.json'
    invitation = mac('invite', 'test-client', '--peer-id', public, '--pod', pod,
                     '--grant-expires-s', '900')
    mac('approve', invitation['approval_id'], '--save-invite', ticket)
    offer = json.loads(ticket.read_text())
    offer['server'] = address
    ticket.write_text(json.dumps(offer))
    server = root / 'server.json'
    server.write_text(json.dumps(address))
    guest.put(ticket, guest.path('invite.json'))
    guest.put(server, guest.path('server.json'))
    pair = [guest.cli, 'pair', guest.path('invite.json'), '--key', key,
            '--output', guest.path('session')]
    guest.run(*pair)
    guest.run(*pair)
    print('PASS pairing and retry', flush=True)
    remote = [guest.cli, '--peer', guest.path('server.json'), '--mesh-key', key,
              '--token-file', guest.path('session/worker.token')]

    def peer(*args):
        return answer(guest.run(*remote, *args))

    def denied(*args):
        result = guest.run(*remote, *args, ok=False)
        assert result.returncode and json.loads(result.stdout)['error']['code'] == 'forbidden'

    assert peer('workspace')['access']['pod_id'] == pod
    grant = mac('workspace')['snapshot']['nodes'][0]['pods'][0]['tenants'][0]['token_fingerprint']
    sample = root / 'sample.bin'
    sample.write_bytes(os.urandom(384 * 1024 + 13))
    mac('upload', pod, 'from-mac.bin', sample)
    received = guest.path('received.bin')
    peer('download', pod, 'from-mac.bin', received)
    peer('upload', pod, 'return.bin', received)
    mac('download', pod, 'return.bin', root / 'return.bin')
    assert sample.read_bytes() == (root / 'return.bin').read_bytes()
    print('PASS 393229 byte round trip', flush=True)

    pending = peer('terminal-open', '/bin/sh')
    session = mac('approve', pending['approval_id'])['session_id']
    payload = base64.b64encode(b'printf "CET-%s" 2468\n').decode()
    peer('terminal-write', session, '--data-base64', payload)
    output = b''
    for _ in range(10):
        output += base64.b64decode(peer('terminal-read', session)['data_base64'])
        if b'CET-2468' in output:
            break
        time.sleep(.1)
    assert b'CET-2468' in output
    print('PASS approved host PTY', flush=True)

    mac('permissions', pod, grant)
    denied('terminal-status', session)
    denied('mkdir', pod, 'forbidden')
    assert peer('workspace')['access']['permissions']['write'] is False
    assert len(peer('files', pod)['entries']) == 2
    mac('permissions', pod, grant, '--write')
    peer('mkdir', pod, 'allowed')
    denied('terminal-list')
    mac('revoke-token', grant)
    assert guest.run(*remote, 'workspace', ok=False).returncode != 0
    print('PASS read-only, write-only change and revocation')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('platform', choices=('android', 'windows'))
    parser.add_argument('--binary', required=True, type=Path)
    parser.add_argument('--device', required=True, help='ADB serial or Parallels VM name')
    parser.add_argument('--bridge', type=ipaddress.IPv4Address, default='10.211.55.2')
    args = parser.parse_args()
    if not __debug__:
        parser.error('Run with assertions enabled')
    if not args.binary.is_file() or args.device.startswith('-'):
        parser.error('Provide the built guest executable and an explicit device')
    if not args.bridge.is_private or args.bridge.is_unspecified or args.bridge.is_loopback:
        parser.error('Use a private VM bridge address')
    if args.platform == 'android' and not args.device.startswith('emulator-'):
        parser.error('Use an Android emulator serial')
    guest = Guest(args)
    with tempfile.TemporaryDirectory(prefix='cet-guest-') as folder, guest.workspace():
        root = Path(folder) / 'data'
        with (Path(folder) / 'host.log').open('w') as log:
            daemon = subprocess.Popen(['target/debug/cetd', '--mesh', '--data-dir', root,
                                       '--listen', '127.0.0.1:0', '--gateway-listen', '127.0.0.1:0'],
                                      stdout=log, stderr=log)
            try:
                check(guest, args.binary, root, daemon)
            finally:
                if daemon.poll() is None:
                    daemon.send_signal(signal.SIGINT)
                    daemon.wait(timeout=20)


if __name__ == '__main__':
    main()
