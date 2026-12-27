#!/usr/bin/env python3
"""Real daemon pairing without a preconfigured allowlist for the invited device."""
import json
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import runpy

helpers = runpy.run_path(str(Path(__file__).with_name('smoke-backend.py')))
CET, DAEMON = helpers['CET'], helpers['DAEMON']
execute, wait_for = helpers['execute'], helpers['wait_for']


def stop(process):
    if process.poll() is None:
        process.terminate() if os.name == 'nt' else process.send_signal(signal.SIGINT)
    process.wait(timeout=10)


def pair_denied(args, message=None):
    result = subprocess.run([str(CET), *map(str, args)], capture_output=True,
                            encoding='utf-8', timeout=45)
    assert result.returncode != 0
    if message:
        assert message in result.stderr, 'pair failed for an unexpected reason'


def check_private_outputs(pair, output, temporary):
    if os.name == 'nt':
        return
    assert output.stat().st_mode & 0o777 == 0o700
    for name in ['pair-state.json', 'worker.token', 'host-address.json', 'connections.json']:
        path = output / name
        assert path.stat().st_mode & 0o777 == 0o600
        original = path.read_bytes()
        saved = temporary / f'saved-{name}'
        path.rename(saved)
        # Matching JSON and matching credentials must still reject symlinks.
        path.symlink_to(saved)
        pair_denied(pair, 'not symlinks')
        assert saved.read_bytes() == original
        path.unlink()
        path.symlink_to(temporary / 'absent-target')
        pair_denied(pair, 'not symlinks')
        assert not (temporary / 'absent-target').exists()
        path.unlink()
        os.link(saved, path)
        pair_denied(pair, 'not hard-linked')
        path.unlink()
        saved.rename(path)
        path.chmod(0o644)
        pair_denied(pair, 'must be private')
        path.chmod(0o600)
        assert path.read_bytes() == original
    output.chmod(0o755)
    pair_denied(pair, 'permissions must be 0700')
    output.chmod(0o700)
    linked = temporary / 'linked-output'
    linked.symlink_to(output, target_is_directory=True)
    pair_denied([*pair[:-1], linked], 'private directory')
    linked.unlink()
    token = output / 'worker.token'
    saved = temporary / 'saved-worker.token'
    token.rename(saved)
    pair_denied(pair, 'credential is missing')
    assert not token.exists()  # Never rotate a credential after grant creation.
    saved.rename(token)


def main():
    with tempfile.TemporaryDirectory(prefix='cet-pair-') as temporary:
        tmp = Path(temporary)
        public = {}
        for name in ['invited', 'other', 'stranger', 'lan', 'friend']:
            public[name] = subprocess.check_output([str(CET), 'keygen', str(tmp / f'{name}.key')], encoding='utf-8').strip()
        root = tmp / 'host'
        base = ['--data-dir', root]
        with (tmp / 'daemon.log').open('w') as log:
            def start():
                daemon = subprocess.Popen([str(DAEMON), '--data-dir', str(root), '--listen',
                    '127.0.0.1:0', '--mesh', '--lan', '--allow-peer', public['other']], stdout=log, stderr=log)
                wait_for(lambda: (root / 'mesh-address.json').exists() and
                    json.loads((root / 'daemon.json').read_text(encoding='utf-8'))['pid'] == daemon.pid, daemon)
                # Probe listener; address file generation follows daemon.json.
                wait_for(lambda: execute([*base, 'info'])['ok'], daemon)
                return daemon
            daemon = start()
            try:
                approval = execute([*base, 'create-pod', 'paired'])['data']['approval_id']
                pod = execute([*base, 'approve', approval])['data']['pod_id']
                approval = execute([*base, 'invite', 'paired-worker', '--peer-id', public['invited'], '--pod', pod])['data']['approval_id']
                ticket = tmp / 'invite.json'
                result = execute([*base, 'approve', approval, '--save-invite', ticket])
                assert 'invitation' not in result['data']
                offer = json.loads(ticket.read_text(encoding='utf-8'))
                assert offer['invitation']['peer_id'] == public['invited']
                wrong = subprocess.run([str(CET), 'pair', str(ticket), '--key', str(tmp / 'other.key'),
                    '--output', str(tmp / 'wrong')], capture_output=True, encoding='utf-8', timeout=15)
                assert wrong.returncode != 0 and not (tmp / 'wrong').exists()
                output = tmp / 'client'
                pair = ['pair', ticket, '--key', tmp / 'invited.key', '--output', output]
                # A definitive server denial must not leave a local pairing identity
                # or credential that can block a later valid invitation.
                wrong_offer = json.loads(json.dumps(offer))
                wrong_offer['invitation']['secret'] = '00' * 32
                ticket.write_text(json.dumps(wrong_offer), encoding='utf-8')
                pair_denied(pair, 'pairing denied')
                assert not (output / 'worker.token').exists()
                assert not (output / 'pair-state.json').exists()
                assert not (output / 'connections.json').exists()
                assert not (output / 'host-address.json').exists()
                assert execute([*base, 'pairings'])['data']['invitations'][0]['active'] is False
                ticket.write_text(json.dumps(offer), encoding='utf-8')
                first = execute(pair)
                assert first['data']['replayed'] is False
                token_before = (output / 'worker.token').read_bytes()
                check_private_outputs(pair, output, tmp)
                # A local config conflict must be discovered before another grant.
                conflict = output / 'connections.json'
                conflict.write_text('{}', encoding='utf-8')
                conflict.chmod(0o600)
                pair_denied(pair, 'config differs')
                assert (output / 'worker.token').read_bytes() == token_before
                conflict.unlink()
                assert execute(pair)['data']['replayed'] is True
                # A crash after redemption but before writing config is recoverable.
                (output / 'connections.json').unlink()
                (output / 'host-address.json').unlink()
                assert execute(pair)['data']['replayed'] is True
                assert (output / 'worker.token').read_bytes() == token_before
                replacement_approval = execute([*base, 'invite', 'replacement', '--peer-id', public['invited'], '--pod', pod])['data']['approval_id']
                replacement = tmp / 'replacement.json'
                execute([*base, 'approve', replacement_approval, '--save-invite', replacement])
                pair_denied(['pair', replacement, *pair[2:]], 'different pairing')
                assert (output / 'worker.token').read_bytes() == token_before
                replacement_id = json.loads(replacement.read_text(encoding='utf-8'))['invitation']['id']
                execute([*base, 'revoke-invite', replacement_id])
                config = json.loads((output / 'connections.json').read_text(encoding='utf-8'))
                assert Path(config['connections'][0]['token_file']).samefile(output / 'worker.token')
                remote = ['--peer', root / 'mesh-address.json', '--mesh-key', tmp / 'invited.key',
                    '--token-file', output / 'worker.token']
                workspace = execute([*remote, 'workspace'])['data']
                assert workspace['access'] == {'role': 'tenant', 'pod_id': pod}
                execute([*remote, 'mkdir', pod, 'from-paired-device'])
                other = ['--peer', root / 'mesh-address.json', '--mesh-key', tmp / 'other.key',
                    '--token-file', output / 'worker.token']
                assert execute([*other, 'workspace'], ok=False)['error']['code'] == 'forbidden'
                # Authenticated but unpaired identities cannot reach regular RPC.
                stranger = subprocess.run([str(CET), '--peer', str(root / 'mesh-address.json'),
                    '--mesh-key', str(tmp / 'stranger.key'), '--token-file', str(output / 'worker.token'),
                    'workspace'], capture_output=True, encoding='utf-8', timeout=45)
                assert stranger.returncode != 0
                assert execute([*base, 'pairings'])['data']['invitations'][0]['active'] is True
                stop(daemon)
                (root / 'mesh-address.json').unlink()  # Readiness must wait for the new UDP endpoint.
                daemon = start()
                assert execute([*remote, 'workspace'])['data']['access']['pod_id'] == pod
                execute([*base, 'revoke-invite', offer['invitation']['id']])
                assert execute([*base, 'pairings'])['data']['invitations'][0]['active'] is False
                denied = subprocess.run([str(CET), *map(str, remote), 'workspace'], capture_output=True, encoding='utf-8', timeout=45)
                assert denied.returncode != 0
                # Reuse the new public address, with the original invitation, to verify revocation.
                offer['server'] = json.loads((root / 'mesh-address.json').read_text(encoding='utf-8'))
                ticket.write_text(json.dumps(offer), encoding='utf-8')
                # Refresh only the address fixture, so the retry reaches the server
                # rather than stopping at the intentional config-conflict check.
                (output / 'host-address.json').write_text(json.dumps(offer['server']), encoding='utf-8')
                denied = subprocess.run([str(CET), *map(str, pair)], capture_output=True, encoding='utf-8', timeout=45)
                assert denied.returncode != 0 and 'pairing denied' in denied.stderr
                assert (output / 'worker.token').read_bytes() == token_before
                assert execute([*base, 'audit'])['data']['verified']

                # 短码配对：owner 创建邀请拿到一次性短码，客户端不搬运邀请文件即可兑换，
                # 且同一短码不可重放。
                code_approval = execute([
                    *base, 'invite', 'code-worker', '--peer-id', public['invited'],
                    '--pod', pod])['data']['approval_id']
                created = execute([*base, 'approve', code_approval])['data']
                short_code = created.get('short_code')
                assert short_code and len(short_code) == 9, created
                code_output = tmp / 'code-paired'
                code_pair = subprocess.run([
                    str(CET), 'pair', '--code', short_code,
                    '--peer', str(root / 'mesh-address.json'),
                    '--key', str(tmp / 'invited.key'),
                    '--output', str(code_output)],
                    capture_output=True, encoding='utf-8', timeout=45)
                assert code_pair.returncode == 0, code_pair.stderr
                # 复用生成的凭据访问 workspace，确认短码兑换得到有效授权。
                code_remote = ['--peer', code_output / 'host-address.json',
                               '--mesh-key', tmp / 'invited.key',
                               '--token-file', code_output / 'worker.token']
                assert execute([*code_remote, 'workspace'])['data']['access']['pod_id'] == pod
                # 响应丢失后的安全重试：同一设备、同一输出目录（同一令牌）重放成功，
                # 不产生第二份授权，令牌文件保持不变。
                token_before = (code_output / 'worker.token').read_bytes()
                retry = subprocess.run([
                    str(CET), 'pair', '--code', short_code,
                    '--peer', str(root / 'mesh-address.json'),
                    '--key', str(tmp / 'invited.key'),
                    '--output', str(code_output)],
                    capture_output=True, encoding='utf-8', timeout=45)
                assert retry.returncode == 0, retry.stderr
                assert json.loads(retry.stdout)['data']['replayed'] is True
                assert (code_output / 'worker.token').read_bytes() == token_before
                # 一次性：全新输出目录（新令牌）用同一短码再次兑换被拒。
                replay_output = tmp / 'code-replay'
                replay = subprocess.run([
                    str(CET), 'pair', '--code', short_code,
                    '--peer', str(root / 'mesh-address.json'),
                    '--key', str(tmp / 'invited.key'),
                    '--output', str(replay_output)],
                    capture_output=True, encoding='utf-8', timeout=45)
                assert replay.returncode != 0 and 'pairing denied' in replay.stderr
                assert execute([*base, 'audit'])['data']['verified']

                # 分享舱：一次审批 = 仅 WASM 的 Pod + 绑定朋友公钥的一次性短码；到期自动销毁。
                made = execute([*base, 'approve', execute([
                    *base, 'capsule', 'gift', '--peer-id', public['friend'],
                    '--ttl', '6', '--quota-gb', '1'])['data']['approval_id']])['data']
                assert 'invitation' not in made and made['short_code'], made
                friend_out = tmp / 'friend-capsule'
                joined = subprocess.run([
                    str(CET), 'pair', '--code', made['short_code'],
                    '--peer', str(root / 'mesh-address.json'),
                    '--key', str(tmp / 'friend.key'), '--output', str(friend_out)],
                    capture_output=True, encoding='utf-8', timeout=45)
                assert joined.returncode == 0, joined.stderr
                friend = ['--peer', friend_out / 'host-address.json',
                          '--mesh-key', tmp / 'friend.key',
                          '--token-file', friend_out / 'worker.token']
                assert execute([*friend, 'workspace'])['data']['access']['pod_id'] == made['pod_id']
                note = tmp / 'note.txt'
                note.write_text('from a friend')
                execute([*friend, 'write', made['pod_id'], 'note.txt', str(note)])
                assert 'note.txt' in json.dumps(execute([*friend, 'files', made['pod_id']])['data'])
                # 到期：Pod 从所有者视图消失，朋友的访问同时失效。
                wait_for(lambda: made['pod_id'] not in json.dumps(
                    execute([*base, 'workspace'])['data']['snapshot']['nodes']), daemon, timeout=20)
                gone = subprocess.run([str(CET), *map(str, friend), 'workspace'],
                                      capture_output=True, encoding='utf-8', timeout=45)
                assert gone.returncode != 0, 'friend must lose access when the capsule expires'
                trail = root / 'capsule-audit.jsonl'
                execute([*base, 'export-audit', str(trail)])
                assert 'capsule.expired' in trail.read_text(encoding='utf-8')
                print('PASS: share capsule — one approval, scoped friend access, self-destructs on schedule')

                # 局域网发现：不交换地址文件，只给节点公钥。--lan 让客户端按公钥在
                # 局域网内解析地址；连接仍由 QUIC 握手认证，发现不增加任何信任。
                def lan_blocked():
                    # macOS withholds LAN access until the user grants Local Network;
                    # that says nothing about discovery, so skip (loudly) instead.
                    import socket
                    try:
                        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
                            probe.sendto(b'\0' * 12, ('224.0.0.251', 5353))
                        return False
                    except OSError as error:
                        if os.environ.get('CET_REQUIRE_LAN_TESTS'):
                            raise
                        print(f'LAN access blocked: {error}')
                        return True
                lan_skipped = bool(os.environ.get('CET_SKIP_LAN_TESTS')) or lan_blocked()
                if lan_skipped:
                    print('SKIP: LAN discovery (disabled or blocked)')
                else:
                    host_id = json.loads((root / 'mesh-address.json').read_text(encoding='utf-8'))['id']
                    lan_approval = execute([*base, 'invite', 'lan-viewer', '--peer-id', public['lan']])['data']['approval_id']
                    lan_code = execute([*base, 'approve', lan_approval])['data']['short_code']
                    lan_output = tmp / 'lan-paired'
                    lan_pair = subprocess.run([
                        str(CET), '--lan', 'pair', '--code', lan_code,
                        '--peer-id', host_id, '--key', str(tmp / 'lan.key'),
                        '--output', str(lan_output)],
                        capture_output=True, encoding='utf-8', timeout=60)
                    assert lan_pair.returncode == 0, lan_pair.stderr
                    saved = json.loads((lan_output / 'connections.json').read_text(encoding='utf-8'))
                    assert saved['connections'][0]['lan'] is True
                    address = json.loads((lan_output / 'host-address.json').read_text(encoding='utf-8'))
                    assert address['id'] == host_id and not address.get('addrs'), address
                    lan_remote = ['--lan', '--peer', lan_output / 'host-address.json',
                                  '--mesh-key', tmp / 'lan.key',
                                  '--token-file', lan_output / 'worker.token']
                    assert execute([*lan_remote, 'workspace'])['data']['access']['role'] == 'viewer'
                    # 没有 --lan 的客户端无法仅凭公钥找到节点（不依赖任何组播）。
                    no_lan = subprocess.run([str(CET), *map(str, lan_remote[1:]), 'workspace'],
                        capture_output=True, encoding='utf-8', timeout=60)
                    assert no_lan.returncode != 0
                    assert execute([*base, 'audit'])['data']['verified']
            finally:
                stop(daemon)
    print('PASS: device-bound pairing, short-code pairing, ' + ('' if lan_skipped else 'LAN discovery by public key, ') + 'private files, symlink/hardlink rejection, failed pairing recovery, config preflight, safe retry, scope, stolen-token denial, restart, revocation')


if __name__ == '__main__':
    main()
