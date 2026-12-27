#!/usr/bin/env python3
"""Real cetd + CLI + MCP + QUIC smoke test. Uses only temporary private state."""
import json
import base64
import os
from pathlib import Path
import signal
import socket
import struct
import shutil
import subprocess
import tempfile
import time

REPO = Path(__file__).resolve().parents[1]
SUFFIX = '.exe' if os.name == 'nt' else ''
CET = REPO / 'target' / 'debug' / ('cet' + SUFFIX)
DAEMON = REPO / 'target' / 'debug' / ('cetd' + SUFFIX)


def execute(args, *, ok=True, stdin=None):
    p = subprocess.run([str(CET), *map(str, args)], input=stdin, encoding='utf-8',
                       capture_output=True, timeout=45)
    if ok and p.returncode:
        try:
            error = json.loads(p.stdout).get('error', {})
        except json.JSONDecodeError:
            error = {}
        raise RuntimeError(f"{p.stderr.strip()} {error}".strip())
    if not ok:
        assert p.returncode != 0
    return json.loads(p.stdout)


def wait_for(test, process, timeout=25):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError('daemon exited before readiness')
        try:
            if test():
                return
        except (OSError, json.JSONDecodeError):
            pass  # A discovery file may still be being written.
        time.sleep(0.05)
    raise TimeoutError('daemon readiness timeout')


def main():
    with tempfile.TemporaryDirectory(prefix='cet-smoke-') as temporary:
        tmp = Path(temporary)
        root = tmp / 'runtime'
        key = tmp / 'client.key'
        public = subprocess.check_output([str(CET), 'keygen', str(key)], encoding='utf-8').strip()
        with (tmp / 'daemon.log').open('w') as log:
            daemon = subprocess.Popen([str(DAEMON), '--data-dir', str(root), '--listen',
                                       '127.0.0.1:0', '--tick-ms', '250', '--mesh',
                                       '--allow-peer', public], stdout=log, stderr=log)
            try:
                wait_for(lambda: (root / 'mesh-address.json').exists(), daemon)
                base = ['--data-dir', root]
                pending = execute([*base, 'create-pod', 'compute'])
                assert pending['data']['status'] == 'pending_approval'
                created = execute([*base, 'approve', pending['data']['approval_id']])
                pod = created['data']['pod_id']
                body = tmp / 'hello.txt'
                body.write_text('durable hello', encoding='utf-8')
                execute([*base, 'write', pod, 'hello.txt', body])
                assert execute([*base, 'read', pod, 'hello.txt'])['data']['content'] == 'durable hello'
                job = execute([*base, 'job', pod, REPO / 'examples' / 'answer.wat'])['data']['job_id']
                output = {}
                for _ in range(30):
                    output = execute([*base, 'output', job])['data']
                    if output['job']['state'] == 'succeeded':
                        break
                    time.sleep(0.1)
                assert output['output']['value'] == 42
                input_path = 'inputs/wasm-input.bin'
                input_content = 'wasm artifact input'
                execute([*base, 'mkdir', pod, 'inputs'])
                input_file = tmp / 'wasm-input.txt'
                input_file.write_text(input_content, encoding='utf-8')
                execute([*base, 'write', pod, input_path, input_file])
                input_size = len(input_content.encode('utf-8'))
                wasm_io = tmp / 'copy-input.wat'
                wasm_io.write_text(
                    f'''(module
                        (import "cet" "input_read" (func $read
                            (param i32 i32 i32 i32) (result i32)))
                        (import "cet" "artifact_write" (func $write
                            (param i32 i32) (result i32)))
                        (memory (export "memory") 1)
                        (func (export "run") (result i64)
                            i32.const 0 i32.const 0 i32.const 0 i32.const {input_size}
                            call $read drop
                            i32.const 0 i32.const {input_size} call $write drop
                            i64.const 42))''',
                    encoding='utf-8',
                )
                io_job = execute([
                    *base, 'job', pod, wasm_io,
                    '--input', f'{input_path}={input_size}',
                    '--artifact-limit-bytes', str(input_size),
                ])['data']['job_id']
                io_output = {}
                for _ in range(30):
                    io_output = execute([*base, 'output', io_job])['data']
                    if io_output['job']['state'] in ('succeeded', 'failed'):
                        break
                    time.sleep(0.1)
                assert io_output['job']['state'] == 'succeeded', io_output
                assert io_output['output']['value'] == 42
                assert io_output['output']['artifact'] == {
                    'size_bytes': input_size,
                    'data_base64': base64.b64encode(
                        input_content.encode('utf-8')).decode('ascii'),
                }, io_output
                print('PASS: WASM declared Pod input copied to bounded artifact')
                approval = execute([*base, 'issue-token', 'readonly'])['data']['approval_id']
                viewer_file = tmp / 'viewer.token'
                viewer = execute([*base, 'approve', approval, '--save-token', viewer_file])
                assert 'token' not in viewer['data']
                remote = ['--peer', root / 'mesh-address.json', '--mesh-key', key,
                          '--token-file', viewer_file]
                assert execute([*remote, 'status'])['data']['nodes'][0]['pods'][0]['id'] == pod
                tenant_file = tmp / 'tenant.token'
                pending_tenant = execute([*base, 'issue-token', 'worker', '--pod', pod])['data']['approval_id']
                execute([*base, 'approve', pending_tenant, '--save-token', tenant_file])
                tenant_remote = ['--peer', root / 'mesh-address.json', '--mesh-key', key,
                                 '--token-file', tenant_file]
                execute([*tenant_remote, 'mkdir', pod, 'remote'])
                execute([*tenant_remote, 'write', pod, 'remote/shared.txt', body])
                remote_job = execute([*tenant_remote, 'job', pod, REPO / 'examples' / 'answer.wat'])['data']['job_id']
                for _ in range(30):
                    remote_output = execute([*tenant_remote, 'output', remote_job])['data']
                    if remote_output['job']['state'] == 'succeeded':
                        break
                    time.sleep(0.1)
                assert remote_output['output']['value'] == 42
                assert execute([*tenant_remote, 'read', pod, 'remote/shared.txt'])['data']['content'] == 'durable hello'
                assert execute([*tenant_remote, 'files', 'another/pod'], ok=False)['error']['code'] == 'forbidden'
                workspace = execute([*tenant_remote, 'workspace'])['data']
                assert workspace['access'] == {'role': 'tenant', 'pod_id': pod}
                assert workspace['snapshot']['approvals'] == []
                assert workspace['snapshot']['nodes'][0]['pods'][0]['tenants'] == []
                owner_remote = ['--peer', root / 'mesh-address.json', '--mesh-key', key,
                                '--token-file', root / 'owner.token']
                assert execute([*owner_remote, 'status'], ok=False)['error']['code'] == 'forbidden'
                denied = execute([*base, '--token-file', viewer_file, 'mkdir', pod, 'denied'], ok=False)
                assert denied['error']['code'] == 'forbidden'
                # 审计导出：真实 daemon 上分页导出、独立复核链完整性、拒绝覆盖。
                export_file = root / 'audit-export.jsonl'
                exported = execute([*base, 'export-audit', str(export_file)])['data']
                assert exported['verified'] is True, exported
                assert exported['records'] >= 1, exported
                with open(export_file) as handle:
                    lines = [line for line in handle.read().splitlines() if line]
                assert len(lines) == exported['records'], (len(lines), exported['records'])
                reexport = execute([*base, 'export-audit', str(export_file)], ok=False)
                assert reexport['error']['code'] == 'audit_export'
                print('PASS: audit chain export verified and create-only')
                messages = [
                    {'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {
                        'protocolVersion': '2025-06-18', 'capabilities': {},
                        'clientInfo': {'name': 'smoke', 'version': '1'}}},
                    {'jsonrpc': '2.0', 'method': 'notifications/initialized'},
                    {'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'},
                    {'jsonrpc': '2.0', 'id': 3, 'method': 'tools/call', 'params': {
                        'name': 'node_get_metrics', 'arguments': {'limit': 1}}},
                    {'jsonrpc': '2.0', 'id': 4, 'method': 'resources/list'},
                    {'jsonrpc': '2.0', 'id': 5, 'method': 'resources/list',
                     'params': {'cursor': 'r1:4'}},
                    {'jsonrpc': '2.0', 'id': 6, 'method': 'resources/templates/list'},
                    {'jsonrpc': '2.0', 'id': 7, 'method': 'resources/templates/list',
                     'params': {'cursor': 't1:4'}},
                    {'jsonrpc': '2.0', 'id': 8, 'method': 'resources/read', 'params': {
                        'uri': 'cet://query/workspace'}},
                ]
                mcp = subprocess.run([str(CET), *map(str, base), '--token-file', str(viewer_file), 'mcp'],
                                     input=''.join(json.dumps(m) + '\n' for m in messages),
                                     encoding='utf-8', capture_output=True, timeout=20, check=True)
                replies = [json.loads(line) for line in mcp.stdout.splitlines()]
                assert len(replies) == 8
                assert all(t['annotations']['readOnlyHint'] for t in replies[1]['result']['tools'])
                assert replies[2]['result']['isError'] is False
                assert len(replies[3]['result']['resources']) == 4
                assert replies[3]['result']['nextCursor'] == 'r1:4'
                assert len(replies[4]['result']['resources']) == 4
                assert len(replies[5]['result']['resourceTemplates']) == 4
                assert replies[5]['result']['nextCursor'] == 't1:4'
                assert len(replies[6]['result']['resourceTemplates']) == 4
                resource_workspace = json.loads(
                    replies[7]['result']['contents'][0]['text'])
                assert resource_workspace['access']['role'] == 'viewer'
                messages[-1]['method'] = 'tools/call'
                messages[-1]['params'] = {'name': 'workspace_get', 'arguments': {}}
                tenant_mcp = subprocess.run([str(CET), *map(str, tenant_remote), 'mcp'],
                                           input=''.join(json.dumps(m) + '\n' for m in messages),
                                           encoding='utf-8', capture_output=True, timeout=45, check=True)
                tenant_replies = [json.loads(line) for line in tenant_mcp.stdout.splitlines()]
                scoped = json.loads(tenant_replies[-1]['result']['content'][0]['text'])['data']
                assert scoped['access'] == {'role': 'tenant', 'pod_id': pod}
                assert scoped['snapshot']['events'] == []
                assert len(scoped['snapshot']['nodes'][0]['pods']) == 1

                # 资源订阅：initialize 后订阅 cet://query/events，产生一条审计事件，
                # 随后 ping 触发轮询，应收到 notifications/resources/updated。
                owner_token = root / 'owner.token'
                execute([*base, 'mkdir', pod, 'sub-probe'])
                sub_messages = [
                    {'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {
                        'protocolVersion': '2025-06-18', 'capabilities': {},
                        'clientInfo': {'name': 'smoke', 'version': '1'}}},
                    {'jsonrpc': '2.0', 'method': 'notifications/initialized'},
                    {'jsonrpc': '2.0', 'id': 2, 'method': 'resources/subscribe',
                     'params': {'uri': 'cet://query/events'}},
                    {'jsonrpc': '2.0', 'id': 3, 'method': 'ping'},
                ]
                sub = subprocess.run([
                    str(CET), *map(str, base), '--token-file', str(owner_token), 'mcp'],
                    input=''.join(json.dumps(m) + '\n' for m in sub_messages),
                    encoding='utf-8', capture_output=True, timeout=30, check=True)
                sub_replies = [json.loads(line) for line in sub.stdout.splitlines() if line.strip()]
                updates = [r for r in sub_replies
                           if r.get('method') == 'notifications/resources/updated']
                assert updates, sub_replies
                assert updates[0]['params']['uri'] == 'cet://query/events', updates
                assert any(r.get('id') == 3 for r in sub_replies), sub_replies
                # 退订后同一会话不再推送（以 unsubscribe 成功回执为准）。
                unsub = subprocess.run([
                    str(CET), *map(str, base), '--token-file', str(owner_token), 'mcp'],
                    input=''.join(json.dumps(m) + '\n' for m in [
                        sub_messages[0], sub_messages[1],
                        {'jsonrpc': '2.0', 'id': 2, 'method': 'resources/subscribe',
                         'params': {'uri': 'cet://query/events'}},
                        {'jsonrpc': '2.0', 'id': 3, 'method': 'resources/unsubscribe',
                         'params': {'uri': 'cet://query/events'}},
                    ]),
                    encoding='utf-8', capture_output=True, timeout=30, check=True)
                unsub_replies = [json.loads(line) for line in unsub.stdout.splitlines() if line.strip()]
                assert any(r.get('id') == 3 and r.get('result') == {} for r in unsub_replies), unsub_replies

                # Exercise a real remote PTY, approval discovery, scoped I/O and MCP close.
                if os.name != 'nt':
                    pending_terminal = execute([
                        *tenant_remote, 'terminal-open', '/bin/sh'])['data']
                    assert pending_terminal['status'] == 'pending_approval'
                    terminal = execute([
                        *base, 'approve', pending_terminal['approval_id']])['data']['session_id']
                    listed = execute([*tenant_remote, 'terminal-list'])['data']['sessions']
                    assert [item['session_id'] for item in listed] == [terminal]
                    other_file = tmp / 'other-tenant.token'
                    other_pending = execute([
                        *base, 'issue-token', 'other-worker', '--pod', pod])['data']['approval_id']
                    execute([*base, 'approve', other_pending, '--save-token', other_file])
                    other_remote = ['--peer', root / 'mesh-address.json', '--mesh-key', key,
                                    '--token-file', other_file]
                    denied_terminal = execute([
                        *other_remote, 'terminal-read', terminal], ok=False)
                    assert denied_terminal['error']['code'] == 'forbidden'
                    execute([
                        *tenant_remote, 'terminal-write', terminal,
                        '--data', 'printf quic-terminal-ok\\n\n'])
                    terminal_output = ''
                    for _ in range(40):
                        chunk = execute([
                            *tenant_remote, 'terminal-read', terminal])['data']
                        terminal_output += base64.b64decode(
                            chunk['data_base64']).decode('utf-8', errors='replace')
                        if 'quic-terminal-ok' in terminal_output:
                            break
                        time.sleep(0.05)
                    assert 'quic-terminal-ok' in terminal_output, terminal_output
                    status_messages = [messages[0], messages[1],
                        {'jsonrpc': '2.0', 'id': 20, 'method': 'tools/call', 'params': {
                            'name': 'terminal_status', 'arguments': {
                                'request': {'session_id': terminal}}}}]
                    status_mcp = subprocess.run([
                        str(CET), *map(str, tenant_remote), 'mcp'],
                        input=''.join(json.dumps(m) + '\n' for m in status_messages),
                        encoding='utf-8', capture_output=True, timeout=45, check=True)
                    status_reply = json.loads(status_mcp.stdout.splitlines()[-1])
                    assert status_reply['result']['isError'] is False
                    close_messages = [messages[0], messages[1],
                        {'jsonrpc': '2.0', 'id': 21, 'method': 'tools/call', 'params': {
                            'name': 'terminal_close', 'arguments': {
                                'request': {'session_id': terminal}}}}]
                    close_mcp = subprocess.run([
                        str(CET), *map(str, tenant_remote), 'mcp', '--allow-writes'],
                        input=''.join(json.dumps(m) + '\n' for m in close_messages),
                        encoding='utf-8', capture_output=True, timeout=45, check=True)
                    close_reply = json.loads(close_mcp.stdout.splitlines()[-1])
                    assert close_reply['result']['isError'] is False
                    assert execute([
                        *tenant_remote, 'terminal-status', terminal], ok=False
                    )['error']['code'] == 'forbidden'
                    print('PASS: remote QUIC PTY approval, discovery, scoped I/O and MCP close')

                    if os.environ.get('CET_SCREEN_TEST') == '1':
                        screen_info = execute([*base, 'info'])['data']['core']['capabilities']
                        if not screen_info['screen_capture']:
                            print('Screen capture unavailable (fail-closed)')
                        else:
                            pending_view = execute([
                                *tenant_remote, 'screen-open'])['data']
                            assert pending_view['status'] == 'pending_approval'
                            view = execute([
                                *base, 'approve',
                                pending_view['approval_id']])['data']['session_id']
                            views = execute([
                                *tenant_remote, 'screen-list'])['data']['sessions']
                            assert [item['session_id'] for item in views] == [view]
                            assert execute([
                                *other_remote, 'screen-frame', view], ok=False
                            )['error']['code'] == 'forbidden'
                            frame = execute([
                                *tenant_remote, 'screen-frame', view])['data']
                            image = base64.b64decode(frame['image_base64'])
                            assert (
                                image.startswith(b'\x89PNG\r\n\x1a\n')
                                or image.startswith(b'\xff\xd8')
                            ), frame['driver']
                            assert frame['mime_type'] in ('image/png', 'image/jpeg')
                            assert frame['width'] > 0 and frame['height'] > 0
                            assert len(image) <= 1200000
                            execute([*tenant_remote, 'screen-close', view])
                            assert execute([
                                *tenant_remote, 'screen-frame', view], ok=False
                            )['error']['code'] == 'forbidden'
                            print('PASS: remote QUIC screen approval, image frame and scoped close')

                    # Input injection moves the real pointer, so it is opt-in. Under
                    # Xvfb (scripts/check-linux-docker.sh) the pointer is read back.
                    if os.environ.get('CET_LIVE_INPUT_TEST') == '1':
                        caps = execute([*base, 'info'])['data']['core']['capabilities']
                        if not (caps['screen_capture'] and caps['input_injection']):
                            print('SKIP: remote input (screen capture or input injection unavailable)')
                        else:
                            view = execute([*base, 'approve', execute([
                                *tenant_remote, 'screen-open'])['data']['approval_id']])['data']['session_id']
                            # Watching never implies controlling.
                            assert execute([*tenant_remote, 'input', view, '--move', '0.25,0.5'],
                                           ok=False)['error']['code'] == 'forbidden'
                            asked = execute([*tenant_remote, 'input-enable', view])['data']
                            assert asked['status'] == 'pending_approval'
                            assert execute([*tenant_remote, 'input', view, '--move', '0.25,0.5'],
                                           ok=False)['error']['code'] == 'forbidden'
                            execute([*base, 'approve', asked['approval_id']])
                            assert execute([*other_remote, 'input', view, '--move', '0.5,0.5'],
                                           ok=False)['error']['code'] == 'forbidden'
                            assert execute([*tenant_remote, 'input', view, '--key', 'F13'],
                                           ok=False)['error']['code'] == 'invalid_request'
                            assert execute([*tenant_remote, 'input', view, '--move', '0.25,0.5'])['data']['delivered'] == 1
                            listed = execute([*tenant_remote, 'screen-list'])['data']['sessions']
                            assert listed[0]['input_enabled'] is True
                            if shutil.which('xdotool') and os.environ.get('DISPLAY'):
                                geometry = subprocess.check_output(['xdotool', 'getdisplaygeometry'], text=True).split()
                                width, height = int(geometry[0]), int(geometry[1])
                                where = subprocess.check_output(['xdotool', 'getmouselocation'], text=True)
                                fields = dict(part.split(':') for part in where.split()[:2])
                                assert (int(fields['x']), int(fields['y'])) == (
                                    round(0.25 * (width - 1)), round(0.5 * (height - 1))), where
                            execute([*tenant_remote, 'screen-close', view])
                            assert execute([*tenant_remote, 'input', view, '--move', '0.5,0.5'],
                                           ok=False)['ok'] is False
                            trail = root / 'input-audit.jsonl'
                            execute([*base, 'export-audit', str(trail)])
                            audit = trail.read_text(encoding='utf-8')
                            assert '"remote_input"' in audit and 'closed' in audit
                            assert '"started"' in audit
                            print('PASS: remote QUIC input needs its own approval, is scoped, bounded and audited')

                # Exercise actual T2 through both CLI and the remote MCP path.
                info = execute([*base, 'info'])['data']
                if 't2' in info['core']['capabilities']['isolation_tiers']:
                    approval = execute([*base, 'create-pod', 'native', '--tier', 't2'])['data']['approval_id']
                    native_pod = execute([*base, 'approve', approval])['data']['pod_id']
                    approval = execute([*base, 'native-job', native_pod, '/bin/echo', '--', 'native-cli'])['data']['approval_id']
                    native_job = execute([*base, 'approve', approval])['data']['job_id']
                    wait_for(lambda: execute([*base, 'output', native_job])['data']['job']['state'] == 'succeeded', daemon)
                    assert execute([*base, 'output', native_job])['data']['output']['stdout'] == 'native-cli\n'
                    approval = execute([*base, 'issue-token', 'native-worker', '--pod', native_pod])['data']['approval_id']
                    native_token = tmp / 'native.token'
                    execute([*base, 'approve', approval, '--save-token', native_token])
                    native_remote = ['--peer', root / 'mesh-address.json', '--mesh-key', key, '--token-file', native_token]
                    messages[-1]['params'] = {'name': 'job_submit_native', 'arguments': {
                        'pod_id': native_pod, 'name': 'mcp-native', 'spec': {
                            'program': '/bin/echo', 'args': ['native-mcp'], 'timeout_s': 5,
                            'memory_mb': 128, 'network': 'none'}}}
                    mcp = subprocess.run([str(CET), *map(str, native_remote), 'mcp', '--allow-writes'],
                                         input=''.join(json.dumps(m) + '\n' for m in messages),
                                         encoding='utf-8', capture_output=True, timeout=45, check=True)
                    replies = [json.loads(line) for line in mcp.stdout.splitlines()]
                    assert replies[-1]['result']['isError'] is False
                    approval = json.loads(replies[-1]['result']['content'][0]['text'])['data']['approval_id']
                    native_job = execute([*base, 'approve', approval])['data']['job_id']
                    wait_for(lambda: execute([*native_remote, 'output', native_job])['data']['job']['state'] == 'succeeded', daemon)
                    assert execute([*native_remote, 'output', native_job])['data']['output']['stdout'] == 'native-mcp\n'
                    print('PASS: T2 native CLI and remote MCP approval/execution/output')
                else:
                    print('T2 unavailable (fail-closed):', info['sandbox']['reason'])
                execute([*base, 'revoke-token', viewer['data']['id']])
                assert execute([*remote, 'status'], ok=False)['error']['code'] == 'unauthorized'
                address = json.loads((root / 'daemon.json').read_text(encoding='utf-8'))['listen']
                host, port = address.rsplit(':', 1)
                with socket.create_connection((host, int(port)), timeout=3) as stream:
                    stream.sendall(struct.pack('!I', 2 * 1024 * 1024 + 1))
                    assert stream.recv(1) == b''
                assert execute([*base, 'audit'])['data']['verified']
            finally:
                if os.name == 'nt':
                    daemon.terminate()
                else:
                    daemon.send_signal(signal.SIGINT)
                daemon.wait(timeout=10)
            restarted = subprocess.Popen([str(DAEMON), '--data-dir', str(root), '--listen',
                                          '127.0.0.1:0'], stdout=log, stderr=log)
            try:
                wait_for(lambda: json.loads((root / 'daemon.json').read_text(encoding='utf-8'))['pid'] == restarted.pid, restarted)
                assert execute([*base, 'read', pod, 'hello.txt'])['data']['content'] == 'durable hello'
                assert execute([*base, 'output', job])['data']['output']['value'] == 42
                durable_io = execute([*base, 'output', io_job])['data']
                assert durable_io['job']['state'] == 'succeeded', durable_io
                assert durable_io['output']['artifact'] == {
                    'size_bytes': input_size,
                    'data_base64': base64.b64encode(
                        input_content.encode('utf-8')).decode('ascii'),
                }, durable_io
                print('PASS: WASM artifact remains readable after daemon restart')
            finally:
                if os.name == 'nt':
                    restarted.terminate()
                else:
                    restarted.send_signal(signal.SIGINT)
                restarted.wait(timeout=10)
    print('PASS: daemon, CLI, MCP, scoped authorization, QUIC, WASM, frame limits, restart persistence')


if __name__ == '__main__':
    main()
