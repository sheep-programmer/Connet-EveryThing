#!/usr/bin/env python3
"""Real daemon + CLI + local QUIC binary transfer smoke; no Python dependencies.

Build separately (this script never takes Cargo's lock):
    cargo build --locked -p cet -p cetd
    python3 scripts/smoke-transfers.py
Set CET_BIN / CETD_BIN to exercise another build. All state is temporary/private.
"""
import base64
import json
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import time

REPO = Path(__file__).resolve().parents[1]
SUFFIX = '.exe' if os.name == 'nt' else ''
CET = Path(os.environ.get('CET_BIN', REPO / 'target' / 'debug' / ('cet' + SUFFIX)))
DAEMON = Path(os.environ.get('CETD_BIN', REPO / 'target' / 'debug' / ('cetd' + SUFFIX)))
CHUNK = 65536
# Largest chunk this build accepts; a smaller chunk is always valid.
CHUNK_CAP = 262144
# Largest batch a request may carry; a smaller batch is always valid.
CHUNKS_PER_REQUEST = 4


def cli(args, *, ok=True, stdin=None):
    process = subprocess.run([str(CET), *map(str, args)], input=stdin, encoding='utf-8',
                             capture_output=True, timeout=90)
    if ok and process.returncode:
        # stdout can contain token delivery; never dump it on errors.
        raise RuntimeError(f'CLI failed: {process.stderr}')
    if not ok:
        assert process.returncode != 0, 'operation unexpectedly succeeded'
    result = json.loads(process.stdout)
    assert result['ok'] is ok
    return result, process.stderr


def execute(args, **kwargs):
    return cli(args, **kwargs)[0]


def request(args, kind, *, write=False, ok=True, **fields):
    action = {'op': 'command' if write else 'query',
              'command' if write else 'query': {'type': kind, **fields}}
    return execute([*args, 'request', '-'], stdin=json.dumps(action), ok=ok)


def wait_for(test, process, timeout=30):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError('daemon exited before readiness')
        try:
            if test():
                return
        except (OSError, json.JSONDecodeError, KeyError):
            pass
        time.sleep(0.05)
    raise TimeoutError('daemon readiness timeout')


def stop(process):
    if process.poll() is None:
        if os.name == 'nt':
            process.terminate()
        else:
            process.send_signal(signal.SIGINT)
        try:
            process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=5)


def mcp(args, calls, *, writes=False):
    messages = [
        {'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {
            'protocolVersion': '2025-06-18', 'capabilities': {},
            'clientInfo': {'name': 'transfer-smoke', 'version': '1'}}},
        {'jsonrpc': '2.0', 'method': 'notifications/initialized'},
        {'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'},
    ]
    messages.extend({'jsonrpc': '2.0', 'id': i + 3, 'method': 'tools/call',
                     'params': {'name': name, 'arguments': arguments}}
                    for i, (name, arguments) in enumerate(calls))
    process = subprocess.run([str(CET), *map(str, args), 'mcp',
                              *(['--allow-writes'] if writes else [])],
                             input=''.join(json.dumps(m) + '\n' for m in messages),
                             encoding='utf-8', capture_output=True, timeout=90)
    if process.returncode:
        raise RuntimeError(process.stderr)
    return [json.loads(line) for line in process.stdout.splitlines()]


def tool_data(reply):
    assert reply['result']['isError'] is False
    return json.loads(reply['result']['content'][0]['text'])['data']


def main():
    assert CET.is_file() and DAEMON.is_file(), 'build cet and cetd before running this script'
    with tempfile.TemporaryDirectory(prefix='cet-smoke-transfers-') as temporary:
        tmp = Path(temporary)
        root = tmp / 'runtime'
        key = tmp / 'client.key'
        public = subprocess.check_output([str(CET), 'keygen', str(key)], encoding='utf-8').strip()
        with (tmp / 'daemon.log').open('w') as log:
            def start():
                process = subprocess.Popen([str(DAEMON), '--data-dir', str(root), '--listen',
                    '127.0.0.1:0', '--tick-ms', '250', '--mesh', '--allow-peer', public],
                    stdout=log, stderr=log)
                try:
                    wait_for(lambda: (root / 'mesh-address.json').is_file()
                        and json.loads((root / 'daemon.json').read_text(encoding='utf-8'))['pid'] == process.pid, process)
                except BaseException:
                    stop(process)
                    raise
                return process

            daemon = start()
            try:
                local = ['--data-dir', root]

                def create_pod(name):
                    pending = execute([*local, 'create-pod', name])['data']['approval_id']
                    return execute([*local, 'approve', pending])['data']['pod_id']

                def token(name, pod=None):
                    path = tmp / f'{name}.token'
                    pending = execute([*local, 'issue-token', name,
                        *(['--pod', pod] if pod else [])])['data']['approval_id']
                    execute([*local, 'approve', pending, '--save-token', path])
                    return path

                pod, other_pod = create_pod('binary'), create_pod('other')
                tenant = token('tenant', pod)
                viewer = token('viewer')
                remote = ['--peer', root / 'mesh-address.json', '--mesh-key', key,
                          '--token-file', tenant]
                readonly = [*local, '--token-file', viewer]
                # Contains every byte value, NUL, and invalid UTF-8; over 256 KiB.
                payload = bytes(range(256)) * 1280 + b'\x00\xff\x80binary-tail'
                assert len(payload) > 256 * 1024
                source = tmp / 'source.bin'
                source.write_bytes(payload)

                for transport, name in [(local, 'local.bin'), (remote, 'quic.bin')]:
                    result, stderr = cli([*transport, 'upload', pod, name, source])
                    uploaded = result['data']
                    assert uploaded['status'] == 'completed'
                    assert uploaded['size_bytes'] == uploaded['received_bytes'] == len(payload)
                    assert f'transfer_id={uploaded["id"]}' in stderr
                    destination = tmp / f'download-{name}'
                    result = execute([*transport, 'download', pod, name, destination])['data']
                    assert result['status'] == 'completed'
                    assert destination.read_bytes() == payload
                    assert not Path(str(destination) + '.part').exists()
                    if os.name != 'nt':
                        assert destination.stat().st_mode & 0o777 == 0o600
                    execute([*transport, 'download', pod, name, destination], ok=False)
                    assert destination.read_bytes() == payload

                info = request(remote, 'file_info', pod_id=pod, path='quic.bin')['data']
                digest = info['blake3']
                assert len(digest) == 64 and info['size_bytes'] == len(payload)
                first_chunk = request(remote, 'read_file_chunk', pod_id=pod, path='quic.bin',
                                      offset=0, limit=CHUNK)['data']
                assert base64.b64decode(first_chunk['data_base64'], validate=True) == payload[:CHUNK]
                assert first_chunk['eof'] is False
                # One answer may carry a span of chunks; the client concatenates them in order.
                span = request(remote, 'read_file_chunks', pod_id=pod, path='quic.bin',
                               offset=0, limit=CHUNK, count=CHUNKS_PER_REQUEST)['data']
                assert span['offset'] == 0 and span['size_bytes'] == len(payload)
                joined = b''.join(base64.b64decode(p, validate=True) for p in span['data_base64'])
                assert joined == payload[:CHUNK * CHUNKS_PER_REQUEST]
                assert span['eof'] == (len(payload) == CHUNK * CHUNKS_PER_REQUEST)
                request(remote, 'read_file_chunks', ok=False, pod_id=pod, path='quic.bin',
                        offset=0, limit=CHUNK, count=CHUNKS_PER_REQUEST + 1)

                def begin(name):
                    return request(remote, 'begin_upload', write=True, pod_id=pod, path=name,
                        size_bytes=len(payload), blake3=digest, expires_s=86400)['data']

                partial = begin('resumed.bin')
                transfer_id = partial['id']
                chunk_fields = {'pod_id': pod, 'transfer_id': transfer_id, 'offset': 0,
                                'data_base64': base64.b64encode(payload[:CHUNK]).decode('ascii')}
                for _ in range(2):
                    ack = request(remote, 'write_upload_chunk', write=True, **chunk_fields)['data']
                    assert ack['received_bytes'] == CHUNK  # Lost-ack duplicate is idempotent.
                request(remote, 'write_upload_chunk', write=True, ok=False,
                        **{**chunk_fields, 'data_base64': base64.b64encode(b'x' * CHUNK).decode('ascii')})
                # A chunk past the acknowledged offset is a pipelining client, not a bad request:
                # it is flushed, but the acknowledgement still stops at the gap until it closes.
                ahead = request(remote, 'write_upload_chunk', write=True,
                                **{**chunk_fields, 'offset': CHUNK + 1,
                                   'data_base64': base64.b64encode(b'x').decode('ascii')})['data']
                assert ahead['received_bytes'] == CHUNK
                request(remote, 'write_upload_chunk', write=True, ok=False,
                        **{**chunk_fields, 'offset': len(payload), 'data_base64': 'AA=='})
                request(remote, 'write_upload_chunk', write=True, ok=False,
                        **{**chunk_fields, 'offset': CHUNK,
                           'data_base64': base64.b64encode(b'x' * (CHUNK_CAP + 1)).decode('ascii')})
                assert execute([*remote, 'transfer', pod, transfer_id])['data']['received_bytes'] == CHUNK
                # One request may carry a batch of contiguous chunks, acknowledged as one offset.
                batch_fields = {'pod_id': pod, 'transfer_id': transfer_id, 'offset': CHUNK,
                                'data_base64': [base64.b64encode(payload[CHUNK:2 * CHUNK]).decode('ascii'),
                                                base64.b64encode(payload[2 * CHUNK:3 * CHUNK]).decode('ascii')]}
                for _ in range(2):
                    ack = request(remote, 'write_upload_chunks', write=True, **batch_fields)['data']
                    assert ack['received_bytes'] == 3 * CHUNK  # Lost-ack batch retry is idempotent.
                conflicting = {**batch_fields,
                               'data_base64': [base64.b64encode(b'x' * CHUNK).decode('ascii'),
                                               batch_fields['data_base64'][1]]}
                request(remote, 'write_upload_chunks', write=True, ok=False, **conflicting)
                request(remote, 'write_upload_chunks', write=True, ok=False,
                        **{**batch_fields, 'data_base64': []})
                request(remote, 'write_upload_chunks', write=True, ok=False,
                        **{**batch_fields, 'data_base64': ['AA=='] * (CHUNKS_PER_REQUEST + 1)})
                # An out-of-order batch past the frontier is a pipelining client: accepted and
                # flushed, but it advances nothing until the gap closes.
                ahead_batch = request(remote, 'write_upload_chunks', write=True,
                                      **{**batch_fields, 'offset': 3 * CHUNK + 1,
                                         'data_base64': [base64.b64encode(b'x' * CHUNK).decode('ascii')]})['data']
                assert ahead_batch['received_bytes'] == 3 * CHUNK
                # Beyond the reserved size is refused even out of order.
                request(remote, 'write_upload_chunks', write=True, ok=False,
                        **{**batch_fields, 'offset': len(payload) - CHUNK + 1,
                           'data_base64': [base64.b64encode(b'x' * CHUNK).decode('ascii')]})
                assert execute([*remote, 'transfer', pod, transfer_id])['data']['received_bytes'] == 3 * CHUNK
                listing = execute([*remote, 'transfers', pod])['data']
                assert listing['chunk_bytes'] == CHUNK_CAP and listing['max_file_bytes'] == 1073741824
                assert listing['chunks_per_request'] == CHUNKS_PER_REQUEST
                assert listing['write_ahead_bytes'] >= 8 * 1024 * 1024
                assert any(t['id'] == transfer_id for t in listing['transfers'])

                # Exercise persisted offset recovery across a real daemon restart.
                stop(daemon)
                (root / 'mesh-address.json').unlink()
                daemon = start()
                wrong = tmp / 'wrong.bin'
                wrong.write_bytes(b'x' * len(payload))
                execute([*remote, 'upload', pod, 'resumed.bin', wrong, '--resume', transfer_id], ok=False)
                execute([*remote, 'upload', pod, 'different.bin', source, '--resume', transfer_id], ok=False)
                assert execute([*remote, 'transfer', pod, transfer_id])['data']['received_bytes'] == 3 * CHUNK
                resumed = execute([*remote, 'upload', pod, 'resumed.bin', source,
                                   '--resume', transfer_id])['data']
                assert resumed['id'] == transfer_id and resumed['status'] == 'completed'
                # Completion retry is also safe (e.g. the final response was lost).
                assert execute([*remote, 'upload', pod, 'resumed.bin', source,
                                '--resume', transfer_id])['data']['id'] == transfer_id
                destination = tmp / 'resumed.bin'
                execute([*remote, 'download', pod, 'resumed.bin', destination])
                assert destination.read_bytes() == payload

                aborted = begin('aborted.bin')['id']
                assert execute([*remote, 'abort-upload', pod, aborted])['data']['status'] == 'aborted'
                execute([*remote, 'upload', pod, 'aborted.bin', source, '--resume', aborted], ok=False)

                # Scope checks go through the actual remote transport and API auth.
                for kind, fields in [
                    ('transfers', {}), ('transfer', {'transfer_id': transfer_id}),
                    ('file_info', {'path': 'quic.bin'}),
                    ('read_file_chunk', {'path': 'quic.bin', 'offset': 0, 'limit': 1}),
                    ('read_file_chunks', {'path': 'quic.bin', 'offset': 0, 'limit': 1, 'count': 1}),
                ]:
                    denied = request(remote, kind, ok=False, pod_id=other_pod, **fields)
                    assert denied['error']['code'] == 'forbidden'
                for transport, target in [(remote, other_pod), (readonly, pod)]:
                    for kind, fields in [
                        ('begin_upload', {'path': 'denied.bin', 'size_bytes': len(payload),
                                          'blake3': digest, 'expires_s': 60}),
                        ('write_upload_chunk', {'transfer_id': transfer_id, 'offset': 0, 'data_base64': 'AA=='}),
                        ('write_upload_chunks', {'transfer_id': transfer_id, 'offset': 0, 'data_base64': ['AA==']}),
                        ('complete_upload', {'transfer_id': transfer_id}),
                        ('abort_upload', {'transfer_id': transfer_id}),
                    ]:
                        denied = request(transport, kind, write=True, ok=False, pod_id=target, **fields)
                        assert denied['error']['code'] == 'forbidden'

                reads = mcp(remote, [
                    ('pod_fs_info', {'pod_id': pod, 'path': 'quic.bin'}),
                    ('pod_fs_read_chunk', {'pod_id': pod, 'path': 'quic.bin', 'offset': 0, 'limit': CHUNK}),
                    ('pod_fs_read_span', {'pod_id': pod, 'path': 'quic.bin', 'offset': 0,
                                          'limit': CHUNK, 'count': 2}),
                    ('pod_transfers_list', {'pod_id': pod}),
                    ('pod_transfer_get', {'pod_id': pod, 'transfer_id': transfer_id}),
                    ('pod_upload_abort', {'pod_id': pod, 'transfer_id': transfer_id}),
                ])
                assert all(t['annotations']['readOnlyHint'] for t in reads[1]['result']['tools'])
                assert tool_data(reads[2]) == info
                assert base64.b64decode(tool_data(reads[3])['data_base64'], validate=True) == payload[:CHUNK]
                span_parts = tool_data(reads[4])['data_base64']
                assert [base64.b64decode(p, validate=True) for p in span_parts] == \
                    [payload[:CHUNK], payload[CHUNK:2 * CHUNK]]
                assert tool_data(reads[5])['chunk_bytes'] == CHUNK_CAP
                assert tool_data(reads[6])['status'] == 'completed'
                assert reads[7]['error']['code'] == -32602  # Hidden writes cannot be called directly.
                writes = mcp(remote, [('pod_upload_begin', {'pod_id': pod, 'path': 'mcp.bin',
                    'size_bytes': len(payload), 'blake3': digest, 'expires_s': 60})], writes=True)
                mcp_id = tool_data(writes[2])['id']
                # Two chunks per call: the batch tool is the only way an MCP client reaches the
                # same acknowledgement path the CLI and GUI pipelines use.
                calls = [('pod_upload_write_chunks', {'pod_id': pod, 'transfer_id': mcp_id,
                    'offset': offset, 'data_base64': [
                        base64.b64encode(payload[part:part + CHUNK]).decode('ascii')
                        for part in (offset, offset + CHUNK)]})
                    for offset in range(0, len(payload), 2 * CHUNK)]
                calls.append(('pod_upload_complete', {'pod_id': pod, 'transfer_id': mcp_id}))
                completed = mcp(remote, calls, writes=True)
                assert all(reply['result']['isError'] is False for reply in completed[2:])
                assert tool_data(completed[-1])['status'] == 'completed'
                mcp_download = tmp / 'mcp.bin'
                execute([*remote, 'download', pod, 'mcp.bin', mcp_download])
                assert mcp_download.read_bytes() == payload
                denied = mcp(readonly, [('pod_upload_begin', {'pod_id': pod, 'path': 'denied.bin',
                    'size_bytes': 0, 'blake3': digest, 'expires_s': 60})], writes=True)
                assert denied[-1]['result']['isError'] is True
                error = json.loads(denied[-1]['result']['content'][0]['text'])['error']
                assert error['code'] == 'forbidden'  # Profile flag never grants backend permission.

                empty = tmp / 'empty'
                empty.write_bytes(b'')
                execute([*remote, 'upload', pod, 'empty.bin', empty])
                execute([*remote, 'download', pod, 'empty.bin', tmp / 'empty-download'])
                assert (tmp / 'empty-download').read_bytes() == b''
                assert execute([*local, 'audit'])['data']['verified']
            finally:
                stop(daemon)
    print('PASS: >256 KiB binary local/QUIC upload+download, BLAKE3, create-only, '
          'restart/resume, duplicate/conflicting chunks, abort, scope, MCP profiles (batch writes and spans), empty files')


if __name__ == '__main__':
    main()
