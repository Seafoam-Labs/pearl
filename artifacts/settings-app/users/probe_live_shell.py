#!/usr/bin/env python3
"""Diagnostic: speak the Settings frontend protocol to the live shell and check
how it answers page.enter for the new `users` route. Opens no window."""
import json
import socket
import sys

RUNTIME = '/run/user/1000'
SESSION_DIR = '454d5f292ef28313cb01a13f1396cf79'
DISPLAY = RUNTIME + '/wayland-1'


def rpc(path, message, timeout=5):
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(timeout)
        sock.connect(path)
        sock.sendall(json.dumps(message).encode() + b'\n')
        with sock.makefile('rb') as handle:
            return json.loads(handle.readline())


def main():
    aqueous = RUNTIME + '/aqueous/' + SESSION_DIR + '/ipc.sock'
    hello = rpc(aqueous, {'ipc': 1, 'id': '1', 'op': 'hello', 'params': {}})
    session = hello['result']['session']
    print('aqueous session:', session)
    settings = RUNTIME + '/pearl/' + session + '/settings.sock'
    sock = socket.socket(socket.AF_UNIX)
    sock.settimeout(5)
    sock.connect(settings)
    handle = sock.makefile('rb')
    seq = 0
    epoch = None

    def request(op, params=None):
        nonlocal seq, epoch
        seq += 1
        message = {'settings': 1, 'id': str(seq), 'session': session,
                   'display': DISPLAY, 'op': op}
        if epoch is not None:
            message['epoch'] = epoch
        if params is not None:
            message['params'] = params
        sock.sendall(json.dumps(message).encode() + b'\n')
        reply = json.loads(handle.readline())
        if op == 'hello' and reply.get('ok'):
            epoch = reply['result']['epoch']
        return reply

    reply = request('hello')
    print('hello ok:', reply.get('ok'))
    result = reply.get('result', {})
    caps = result.get('capabilities', {})
    print('shell pearl_version:', caps.get('pearl_version'))
    print('user_password capability:', caps.get('user_password'))
    for page in ('overview', 'users', 'overview', 'startup', 'users', 'about'):
        reply = request('page.enter', {'page': page})
        ok = reply.get('ok')
        err = reply.get('err', {}).get('code') if not ok else None
        print(f'page.enter {page:9s} -> ok={ok} err={err}')
    sock.close()
    return 0


if __name__ == '__main__':
    sys.exit(main())