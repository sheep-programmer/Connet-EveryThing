#!/usr/bin/env python3
"""Every MCP tool against a real daemon: reads return data, writes queue for the owner,
dangerous tools are only checked for refusals, and the read-only profile refuses writes.

Build first: cargo build -p cet -p cetd. Optional: pip install blake3 (for the upload step).
macOS steps (TextEdit) are skipped elsewhere.
"""
import base64
import json
import os
import platform
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
SUFFIX = '.exe' if os.name == 'nt' else ''
CET = REPO / 'target' / 'debug' / ('cet' + SUFFIX)
CETD = REPO / 'target' / 'debug' / ('cetd' + SUFFIX)
MAC = platform.system() == 'Darwin'

try:
    import blake3
except ImportError:  # the upload step is skipped without it
    blake3 = None


class Mcp:
    def __init__(self, args):
        self.proc = subprocess.Popen([str(CET), *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, text=True, bufsize=1)
        self.next_id = 1
        self.request('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {},
                                    'clientInfo': {'name': 'smoke-mcp-tools', 'version': '0'}})
        self.notify('notifications/initialized')

    def _send(self, message):
        self.proc.stdin.write(json.dumps(message) + '\n')
        self.proc.stdin.flush()

    def notify(self, method):
        self._send({'jsonrpc': '2.0', 'method': method})

    def request(self, method, params=None):
        ident = self.next_id
        self.next_id += 1
        message = {'jsonrpc': '2.0', 'id': ident, 'method': method}
        if params is not None:
            message['params'] = params
        self._send(message)
        while True:
            line = self.proc.stdout.readline()
            if not line:
                raise RuntimeError(f'mcp exited: {self.proc.stderr.read()}')
            reply = json.loads(line)
            if reply.get('id') == ident:
                return reply['result'] if 'result' in reply else {'protocol_error': reply['error']}

    def tools(self):
        return self.request('tools/list')['tools']

    def call(self, name, arguments):
        r = self.request('tools/call', {'name': name, 'arguments': arguments})
        if 'protocol_error' in r:
            return {'kind': 'protocol_error', 'payload': r['protocol_error']}
        text = r['content'][0]['text']
        try:
            payload = json.loads(text)
        except json.JSONDecodeError:
            payload = text
        return {'kind': 'error' if r.get('isError') else 'ok', 'payload': payload}

    def close(self):
        self.proc.stdin.close()
        self.proc.wait(timeout=10)


class Daemon:
    def __init__(self):
        self.root = Path(tempfile.mkdtemp(prefix='cet-mcp-tools-'))
        self.data = self.root / 'data'
        self.data.mkdir()
        self.proc = subprocess.Popen([str(CETD), '--data-dir', str(self.data), '--listen', '127.0.0.1:0',
                                      '--gateway-listen', '127.0.0.1:0'],
                                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        deadline = time.monotonic() + 25
        while not (self.data / 'daemon.json').exists():
            if time.monotonic() > deadline or self.proc.poll() is not None:
                raise RuntimeError('daemon did not start')
            time.sleep(0.1)

    def owner(self, *extra):
        return Mcp(['--data-dir', str(self.data), '--token-file', str(self.data / 'owner.token'), 'mcp', *extra])

    def cli(self, *args):
        p = subprocess.run([str(CET), '--data-dir', str(self.data), *args], capture_output=True, text=True)
        if p.returncode:
            # Say what the core answered, not only the exit status.
            raise RuntimeError(f'cet {" ".join(args[:1])} failed: {(p.stdout + p.stderr).strip()[:400]}')
        return json.loads(p.stdout)

    def close(self):
        self.proc.terminate()
        try:
            self.proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.proc.kill()
        shutil.rmtree(self.root, ignore_errors=True)


results = []


def check(name, ok, detail=''):
    results.append((name, bool(ok)))
    print(('PASS ' if ok else 'FAIL ') + name + (f'  {detail[:160]}' if detail and not ok else ''), flush=True)


def wait_for(fn, seconds=20):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        value = fn()
        if value:
            return value
        time.sleep(0.5)
    return None


def main():
    if not CET.exists() or not CETD.exists():
        raise SystemExit('build first: cargo build -p cet -p cetd')
    d = Daemon()
    try:
        pod_id = d.cli('create-pod', 'mcp-tools')
        pod_id = d.cli('approve', pod_id['data']['approval_id'])['data']['pod_id']
        m = d.owner('--allow-writes')
        call = m.call

        names = {t['name'] for t in m.tools()}
        check('the server lists 56 tools', len(names) == 56, str(len(names)))

        # Reads that need no entity.
        for name in ['workspace_get', 'node_get_info', 'mesh_snapshot', 'node_get_metrics', 'events_list',
                     'audit_list', 'terminal_list', 'remote_view_list', 'cluster_models_list', 'cluster_run_status']:
            r = call(name, {})
            check(f'{name} returns data', r['kind'] == 'ok', str(r['payload']))
        r = wait_for(lambda: (lambda x: x if x['kind'] == 'ok' else None)(call('cluster_devices_list', {})))
        check('cluster_devices_list answers once the hardware probe is ready', r is not None)
        if MAC:
            r = call('apps_list', {})
            check('apps_list returns installed apps', r['kind'] == 'ok' and len(r['payload']['data']['apps']) > 0, str(r['payload']))
            fr = call('app_front', {})
            front_ok = fr['kind'] == 'ok' and fr['payload']['data'].get('bundle_id') and isinstance(fr['payload']['data'].get('sensitive'), bool)
            # The front process can be one without an app bundle; that must be a clear error, not an invented id.
            check('app_front names the front app, or says why it cannot', front_ok or fr['kind'] == 'error', str(fr['payload']))

        # Pod file system.
        check('pod_fs_mkdir', call('pod_fs_mkdir', {'pod_id': pod_id, 'path': 'mcp'})['kind'] == 'ok')
        check('pod_fs_write', call('pod_fs_write', {'pod_id': pod_id, 'path': 'mcp/hello.txt', 'content': 'hello from mcp'})['kind'] == 'ok')
        r = call('pod_fs_read', {'pod_id': pod_id, 'path': 'mcp/hello.txt'})
        check('pod_fs_read returns what was written', r['kind'] == 'ok' and r['payload']['data']['content'] == 'hello from mcp', str(r['payload']))
        r = call('pod_fs_list', {'pod_id': pod_id})
        check('pod_fs_list shows the folder', r['kind'] == 'ok' and any(e['name'] == 'mcp' for e in r['payload']['data']['entries']))
        r = call('pod_fs_info', {'pod_id': pod_id, 'path': 'mcp/hello.txt'})
        check('pod_fs_info reports the size', r['kind'] == 'ok' and r['payload']['data']['size_bytes'] == len(b'hello from mcp'), str(r['payload']))
        r = call('pod_fs_read_chunk', {'pod_id': pod_id, 'path': 'mcp/hello.txt', 'offset': 0, 'limit': 5})
        check('pod_fs_read_chunk reads a range', r['kind'] == 'ok' and base64.b64decode(r['payload']['data']['data_base64']) == b'hello', str(r['payload']))

        # Resumable upload with the real blake3.
        if blake3 is None:
            print('SKIP upload steps: pip install blake3 to run them')
        else:
            data = b'binary-payload-' * 300
            digest = blake3.blake3(data).hexdigest()
            b = call('pod_upload_begin', {'pod_id': pod_id, 'path': 'mcp/up.bin', 'size_bytes': len(data), 'blake3': digest, 'expires_s': 600})
            check('pod_upload_begin', b['kind'] == 'ok', str(b['payload']))
            tid = b['payload']['data']['id']
            check('pod_upload_write_chunk', call('pod_upload_write_chunk', {'pod_id': pod_id, 'transfer_id': tid, 'offset': 0, 'data_base64': base64.b64encode(data).decode()})['kind'] == 'ok')
            check('pod_upload_complete', call('pod_upload_complete', {'pod_id': pod_id, 'transfer_id': tid})['kind'] == 'ok')
            r = call('pod_fs_info', {'pod_id': pod_id, 'path': 'mcp/up.bin'})
            check('the uploaded file has the same blake3', r['kind'] == 'ok' and r['payload']['data']['blake3'] == digest, str(r['payload']))
            check('pod_transfers_list', call('pod_transfers_list', {'pod_id': pod_id})['kind'] == 'ok')
            check('pod_transfer_get', call('pod_transfer_get', {'pod_id': pod_id, 'transfer_id': tid})['kind'] in ('ok', 'error'))
            b2 = call('pod_upload_begin', {'pod_id': pod_id, 'path': 'mcp/aborted.bin', 'size_bytes': 10, 'blake3': blake3.blake3(b'0123456789').hexdigest(), 'expires_s': 600})
            check('pod_upload_abort cancels a transfer', b2['kind'] == 'ok' and call('pod_upload_abort', {'pod_id': pod_id, 'transfer_id': b2['payload']['data']['id']})['kind'] == 'ok')

        # Terminal: a real local shell, but only after the owner approves.
        t = call('terminal_open', {'spec': {'program': '/bin/sh', 'cols': 80, 'rows': 24}})
        check('terminal_open queues for approval', t['kind'] == 'ok' and t['payload']['data'].get('status') == 'pending_approval', str(t['payload']))
        if t['kind'] == 'ok' and t['payload']['data'].get('status') == 'pending_approval':
            d.cli('approve', t['payload']['data']['approval_id'])
            sid = wait_for(lambda: (lambda s: s[0].get('session_id') if s else None)(call('terminal_list', {})['payload'].get('data', {}).get('sessions', [])))
            check('an approved terminal starts a session', sid is not None)
            if sid:
                call('terminal_write', {'request': {'session_id': sid, 'data_base64': base64.b64encode(b'echo MCP_$((6*7))\n').decode()}})
                out = b''
                def read_until():
                    nonlocal out
                    r = call('terminal_read', {'request': {'session_id': sid, 'max_bytes': 4096}})
                    chunk = r['payload'].get('data', {}).get('data_base64', '') if isinstance(r['payload'], dict) else ''
                    out += base64.b64decode(chunk) if chunk else b''
                    return b'MCP_42' in out
                check('terminal_read returns the command output', wait_for(read_until, 15) is not None, out[-120:].decode('utf-8', 'replace'))
                check('terminal_status', call('terminal_status', {'request': {'session_id': sid}})['kind'] == 'ok')
                r = call('terminal_resize', {'request': {'session_id': sid, 'cols': 100, 'rows': 30}})
                check('terminal_resize', r['kind'] == 'ok', str(r['payload']))
                check('terminal_close', call('terminal_close', {'request': {'session_id': sid}})['kind'] == 'ok')

        # Apps (macOS): launch needs approval, the tree is read, an AI write goes through approval and reads back.
        if MAC:
            lr = call('app_launch', {'bundle_id': 'com.apple.TextEdit'})
            check('app_launch queues for approval', lr['kind'] == 'ok' and lr['payload']['data'].get('status') == 'pending_approval', str(lr['payload']))
            d.cli('approve', lr['payload']['data']['approval_id'])
            subprocess.run(['osascript', '-e', 'tell application "TextEdit" to make new document'], capture_output=True)
            tree = wait_for(lambda: (lambda x: x if x['kind'] == 'ok' else None)(call('app_ui_tree', {'bundle_id': 'com.apple.TextEdit'})))
            area = next((e for e in tree['payload']['data']['elements'] if e['role'] == 'AXTextArea'), None) if tree else None
            check('app_ui_tree reads TextEdit with a text area', area is not None)
            if area:
                marker = f'mcp-{int(time.time())}'
                # Bind the write to the window the tree was read from (omitted when untitled).
                window = tree['payload']['data'].get('window')
                bound = {'bundle_id': 'com.apple.TextEdit', 'element': area['id'], 'expect_role': 'AXTextArea', 'action': {'kind': 'set_text', 'text': marker}}
                if window:
                    bound['expect_window'] = window
                sa = call('app_ui_act', {'request': bound})
                check('app_ui_act queues for approval', sa['kind'] == 'ok' and sa['payload']['data'].get('status') == 'pending_approval', str(sa['payload']))
                d.cli('approve', sa['payload']['data']['approval_id'])
                # The approved write is in the core's reply, but the accessibility value can lag
                # a moment behind it, so poll for the marker rather than read once.
                def readback():
                    got = call('app_ui_tree', {'bundle_id': 'com.apple.TextEdit'})
                    return got if marker in json.dumps(got['payload'], ensure_ascii=False) else None
                after = wait_for(readback, seconds=10) or call('app_ui_tree', {'bundle_id': 'com.apple.TextEdit'})
                check('the AI wrote into TextEdit and reads it back', marker in json.dumps(after['payload'], ensure_ascii=False), f"window={after['payload'].get('data', {}).get('window')!r} area_before={area['id']}")
                # A write aimed at a window that is not front: queued, then refused by the owner's approval.
                other = call('app_ui_act', {'request': {'bundle_id': 'com.apple.TextEdit', 'element': area['id'], 'expect_role': 'AXTextArea', 'expect_window': 'no-such-window-zz', 'action': {'kind': 'set_text', 'text': 'should-not-land'}}})
                if other['kind'] == 'ok' and other['payload']['data'].get('status') == 'pending_approval':
                    refused = subprocess.run([str(CET), '--data-dir', str(d.data), 'approve', other['payload']['data']['approval_id']], capture_output=True, text=True)
                    check('the owner approval refuses a write aimed at another window', refused.returncode != 0 and '前窗口已变化' in (refused.stdout + refused.stderr), (refused.stdout + refused.stderr))
                    check('the refused write did not reach TextEdit', 'should-not-land' not in json.dumps(call('app_ui_tree', {'bundle_id': 'com.apple.TextEdit'})['payload'], ensure_ascii=False))
                else:
                    check('a write aimed at another window is queued for approval', False, str(other['payload']))
                bad = call('app_ui_act', {'request': {'bundle_id': 'com.apple.TextEdit', 'element': area['id'], 'expect_role': 'AXButton', 'action': {'kind': 'press'}}})
                queued = bad['kind'] == 'ok' and bad['payload']['data'].get('status') == 'pending_approval'
                check('a wrong expected role is queued', queued, str(bad['payload']))
                if queued:
                    dec = subprocess.run([str(CET), '--data-dir', str(d.data), 'approve', bad['payload']['data']['approval_id']], capture_output=True, text=True)
                    check('the core refuses it when the owner approves (role changed)', 'AXButton' in (dec.stdout + dec.stderr) or dec.returncode != 0, (dec.stdout + dec.stderr))
            logs = call('app_logs', {'bundle_id': 'com.apple.TextEdit', 'minutes': 5, 'limit': 50})
            check('app_logs reads TextEdit by its executable name', logs['kind'] == 'ok' and logs['payload']['data'].get('executable') == 'TextEdit' and isinstance(logs['payload']['data'].get('lines'), list), str(logs['payload']))
            check('app_logs refuses a password manager', call('app_logs', {'bundle_id': 'com.apple.Passwords', 'minutes': 5})['kind'] == 'error')
            # Bring a fresh document to the front and wait for its toolbar, so the name lookups
            # below run against a known window rather than whatever TextEdit restored.
            subprocess.run(['osascript', '-e', 'tell application "TextEdit" to activate', '-e', 'tell application "TextEdit" to make new document'], capture_output=True)
            toolbar = wait_for(lambda: (lambda x: x if x and any(e.get('name') == '文本颜色' for e in x['payload'].get('data', {}).get('elements', [])) else None)(call('app_ui_tree', {'bundle_id': 'com.apple.TextEdit'})), seconds=10)
            check('TextEdit shows the 文本颜色 button before the name lookups', toolbar is not None)
            ghost = call('app_ui_act', {'request': {'bundle_id': 'com.apple.TextEdit', 'find': {'role': 'AXButton', 'name': 'no-such-button-zz'}, 'action': {'kind': 'press'}}})
            check('a name lookup queues for approval', ghost['kind'] == 'ok' and ghost['payload']['data'].get('status') == 'pending_approval', str(ghost['payload']))
            dec = subprocess.run([str(CET), '--data-dir', str(d.data), 'approve', ghost['payload']['data']['approval_id']], capture_output=True, text=True)
            check('the owner approval refuses a name that is not on screen', dec.returncode != 0 and 'no-such-button-zz' in (dec.stdout + dec.stderr), (dec.stdout + dec.stderr))
            real = call('app_ui_act', {'request': {'bundle_id': 'com.apple.TextEdit', 'find': {'role': 'AXButton', 'name': '文本颜色'}, 'action': {'kind': 'press'}}})
            check('a name lookup queues a press of a real button', real['kind'] == 'ok' and real['payload']['data'].get('status') == 'pending_approval', str(real['payload']))
            dec = subprocess.run([str(CET), '--data-dir', str(d.data), 'approve', real['payload']['data']['approval_id']], capture_output=True, text=True)
            check('the owner approval presses the button found by name', dec.returncode == 0 and '"done"' in dec.stdout, (dec.stdout + dec.stderr) + ' buttons=' + str([e.get('name') for e in (call('app_ui_tree', {'bundle_id': 'com.apple.TextEdit'})['payload'].get('data') or {}).get('elements', []) if e.get('role') == 'AXButton']) + ' window=' + str((call('app_ui_tree', {'bundle_id': 'com.apple.TextEdit'})['payload'].get('data') or {}).get('window')))
            subprocess.run(['osascript', '-e', 'tell application "TextEdit" to quit saving no'], capture_output=True)
            pm = call('app_ui_tree', {'bundle_id': 'com.apple.Passwords'})
            check('a password manager tree is refused', pm['kind'] == 'error', str(pm['payload']))

        # Jobs and cluster: only the refusals and unknown-id paths, nothing is run.
        jn = call('job_submit_native', {'pod_id': pod_id, 'name': 'mcp-native', 'spec': {'program': '/usr/bin/true', 'args': [], 'memory_mb': 64, 'network': 'none', 'timeout_s': 5}})
        check('job_submit_native refuses a non-T2 pod', jn['kind'] == 'error' and 'T2' in str(jn['payload']), str(jn['payload']))
        check('job_get_output refuses an unknown job', call('job_get_output', {'job_id': 'no-such-job'})['kind'] == 'error')
        check('job_submit rejects an incomplete spec', call('job_submit', {'pod_id': pod_id, 'name': 'x', 'spec': {}})['kind'] in ('error', 'protocol_error'))
        check('cluster_plan_create refuses an unknown model', call('cluster_plan_create', {'model_id': 'no-such-model', 'sensitivity': 'public'})['kind'] == 'error')
        for name, args in [('cluster_plan_get', {'plan_id': 'nope'}), ('cluster_run_start', {'plan_id': 'nope'}),
                           ('cluster_run_stop', {'run_id': 'nope'}), ('cluster_stage_status', {'run_id': 'nope', 'stage': 0}),
                           ('cluster_metrics', {'run_id': 'nope'})]:
            check(f'{name} fails for unknown ids', call(name, args)['kind'] == 'error')

        # Remote view, remote input and capsules: refusals only. Nothing captures or types.
        check('remote_view_frame refuses an unknown session', call('remote_view_frame', {'request': {'session_id': 'nope'}})['kind'] == 'error')
        check('remote_view_close refuses an unknown session', call('remote_view_close', {'request': {'session_id': 'nope'}})['kind'] == 'error')
        check('remote_input refuses an unknown session', call('remote_input', {'request': {'session_id': 'nope', 'events': [{'type': 'mouse_move', 'x': 0.5, 'y': 0.5}]}})['kind'] == 'error')
        check('remote_input_enable refuses an unknown session', call('remote_input_enable', {'request': {'session_id': 'nope'}})['kind'] == 'error')
        check('capsule_create rejects a bad name by schema', call('capsule_create', {'name': 'bad name!', 'peer_id': 'a' * 64, 'ttl_s': 60, 'quota_gb': 1})['kind'] == 'error')
        m.close()

        # The read-only profile: writes are not listed and refuse a direct call.
        ro = d.owner()
        listed = {t['name'] for t in ro.tools()}
        writes = ['pod_fs_write', 'pod_fs_mkdir', 'app_launch', 'app_ui_act', 'terminal_open', 'job_submit', 'remote_view_open', 'remote_input', 'capsule_create', 'cluster_run_start']
        check('the read-only profile does not list the write tools', not any(w in listed for w in writes))
        refused = [ro.call(w, {'pod_id': 'x', 'path': 'x', 'content': 'x', 'bundle_id': 'com.apple.TextEdit', 'spec': {}, 'name': 'x', 'request': {}, 'peer_id': 'a' * 64, 'ttl_s': 60, 'quota_gb': 1, 'plan_id': 'x'})['kind'] != 'ok' for w in writes]
        check('the read-only profile refuses a direct call to each write tool', all(refused))
        ro.close()
    finally:
        d.close()

    passed = sum(ok for _, ok in results)
    print(f'SUMMARY {passed} pass {len(results) - passed} fail')
    if passed != len(results):
        sys.exit(1)


if __name__ == '__main__':
    try:
        main()
    except (RuntimeError, subprocess.CalledProcessError) as error:
        print(f'FAIL: {error}', file=sys.stderr)
        sys.exit(1)
