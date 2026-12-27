#!/usr/bin/env python3
"""Remote app access over real QUIC: a peer asks, the host owner decides every time.

Two halves run against one temporary host daemon:
- a remote caller holding a tenant credential (a paired peer, not the owner) asks
  the host to launch TextEdit; the request must wait in the host's approval queue,
  attributed to the caller, and nothing starts until the host owner approves;
- the same caller cannot read what is installed on the host;
- the host owner rejects the second request and nothing starts.

macOS only (launches TextEdit). Build first: cargo build -p cet -p cetd.
"""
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
DAEMON = REPO / 'target' / 'debug' / ('cetd' + SUFFIX)


def run(args, *, stdin=None, ok=True):
    process = subprocess.run([str(CET), *map(str, args)], input=stdin, text=True,
                             capture_output=True, timeout=60)
    if ok and process.returncode:
        raise RuntimeError(f'{args}: {process.stderr.strip()} {process.stdout.strip()}')
    return json.loads(process.stdout) if process.stdout.strip() else {}


def textedit_running():
    return subprocess.run(['pgrep', '-x', 'TextEdit'], capture_output=True).returncode == 0


def wait_until(test, seconds=15):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if test():
            return True
        time.sleep(0.5)
    return test()


def quit_textedit():
    # "saving no": the test's documents are throwaway, and a save prompt would block quit.
    subprocess.run(['osascript', '-e', 'tell application "TextEdit" to quit saving no'],
                   capture_output=True, timeout=20)
    assert wait_until(lambda: not textedit_running(), seconds=10), 'TextEdit did not quit'



def main():
    if platform.system() != 'Darwin':
        print('skip: this check launches TextEdit on macOS')
        return 0
    for binary in (CET, DAEMON):
        if not binary.exists():
            raise SystemExit(f'build first: cargo build -p cet -p cetd ({binary})')
    if textedit_running():
        raise SystemExit('quit TextEdit first: this check needs to see it start')

    root = Path(tempfile.mkdtemp(prefix='cet-remote-apps-'))
    key = root / 'caller.key'
    public = subprocess.check_output([str(CET), 'keygen', str(key)], text=True).strip()
    data = root / 'host'
    daemon = subprocess.Popen([str(DAEMON), '--data-dir', str(data), '--listen', '127.0.0.1:0',
                               '--tick-ms', '250', '--mesh', '--allow-peer', public],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        assert wait_until(lambda: (data / 'mesh-address.json').exists()), 'host did not start'
        owner = ['--data-dir', data]

        pod = run([*owner, 'create-pod', 'remote-apps'])
        pod_id = run([*owner, 'approve', pod['data']['approval_id']])['data']['pod_id']
        issued = run([*owner, 'issue-token', 'remote-caller', '--pod', pod_id])
        tenant_file = root / 'caller.token'
        run([*owner, 'approve', issued['data']['approval_id'], '--save-token', tenant_file])

        peer = ['--peer', data / 'mesh-address.json', '--mesh-key', key,
                '--token-file', tenant_file]

        # 1. The remote caller asks to launch. It waits for the host owner.
        asked = run([*peer, 'app-launch', 'com.apple.TextEdit'])
        assert asked['ok'] and asked['data']['status'] == 'pending_approval', asked
        approval_id = asked['data']['approval_id']
        assert not textedit_running(), 'the app started before the host owner approved'
        queue = run([*owner, 'workspace'])['data']['snapshot']['approvals']
        request = next(a for a in queue if a['id'] == approval_id)
        assert request['who'] != 'owner', request
        assert request['target'] == 'com.apple.TextEdit', request
        assert request['action'] == 'app_launch', request
        print(f'[remote] asked over QUIC; host queue shows it from {request["who"]}, waiting')

        # 2. The same caller cannot read what is installed on the host.
        listed = run([*peer, 'request', '-'], stdin=json.dumps(
            {'op': 'query', 'query': {'type': 'app_list'}}), ok=False)
        assert not listed.get('ok'), listed
        print('[remote] reading the host app list is refused for the caller')

        # 3. The host owner approves locally: only now does TextEdit start.
        run([*owner, 'approve', approval_id])
        assert wait_until(textedit_running), 'TextEdit did not start after the host owner approved'
        print('[remote] the host owner approved; TextEdit started')
        quit_textedit()

        # Close what the owner approved, so the rejection check starts clean.
        quit_textedit()

        # 4. A remote press of a named button, approved by the host owner. TextEdit
        #    is opened by the owner first so there is an element to press.
        subprocess.run(['osascript', '-e', 'tell application "TextEdit" to make new document'],
                       capture_output=True, timeout=20)
        press = run([*peer, 'app-press', 'com.apple.TextEdit', '0.1.1',
                     '--role', 'AXButton', '--name', '文本颜色'])
        assert press['data']['status'] == 'pending_approval', press
        press_id = press['data']['approval_id']
        queue = run([*owner, 'workspace'])['data']['snapshot']['approvals']
        pending = next(a for a in queue if a['id'] == press_id)
        assert pending['action'] == 'app_ui_act', pending
        assert '文本颜色' in pending['impact'], pending['impact']
        run([*owner, 'reject', press_id])
        print('[remote] a remote press waited for the host owner and was refused by them')

        # 4a. The same press, approved by the host owner: the press runs and reports done.
        press = run([*peer, 'app-press', 'com.apple.TextEdit', '0.1.1',
                     '--role', 'AXButton', '--name', '文本颜色'])
        assert press['data']['status'] == 'pending_approval', press
        done = run([*owner, 'approve', press['data']['approval_id']])
        assert done['data'] == {'element': '0.1.1', 'done': True}, done
        print('[remote] the host owner approved a remote press; it ran on the host')

        # 4b. The approved path with a visible effect: a remote text entry, approved by
        #     the host owner, must show up in the document. TextEdit's first text area
        #     is 0.0.0 in a new document.
        marker = f'remote-{int(time.time())}'
        typed = run([*peer, 'app-set-text', 'com.apple.TextEdit', '0.0.0',
                     '--role', 'AXTextArea', marker])
        assert typed['data']['status'] == 'pending_approval', typed
        run([*owner, 'approve', typed['data']['approval_id']])
        # Check every open document, not only the front one: TextEdit may restore earlier
        # untitled windows on launch, and the accessibility front window is not always the
        # one AppleScript calls front.
        document = subprocess.run(
            ['osascript', '-e', 'tell application "TextEdit" to get text of every document'],
            capture_output=True, text=True, timeout=20).stdout
        assert marker in document, f'the approved text did not reach any document: {document!r}'
        print('[remote] the host owner approved a remote text entry; it is in the document')

        # 5. A second launch, rejected by the host owner: nothing starts. Step 4 opened
        #    a document, so TextEdit is running again: close it before the check.
        quit_textedit()
        asked = run([*peer, 'app-launch', 'com.apple.TextEdit'])
        assert asked['data']['status'] == 'pending_approval', asked
        run([*owner, 'reject', asked['data']['approval_id']])
        time.sleep(2)
        assert not textedit_running(), 'a rejected remote launch started the app'
        print('[remote] the host owner rejected the second request; nothing started')
        return 0
    finally:
        daemon.terminate()
        daemon.wait(timeout=10)
        shutil.rmtree(root, ignore_errors=True)


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (RuntimeError, AssertionError, StopIteration) as error:
        print(f'FAIL: {error}', file=sys.stderr)
        sys.exit(1)
