"""Exercise shared collection through independent MCP stdio clients."""
import json
import os
from pathlib import Path
import select
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import ExitStack

FAKE = """#!/usr/bin/env python3
import json, os, sys, time
path = os.environ['CALLS']
log = open(path, 'a', buffering=1)
def record(method):
    print(os.getppid(), os.getpid(), method, file=log)
record('start')
while os.path.exists(path + '.pause'):
    time.sleep(0.03)
for line in sys.stdin:
    msg = json.loads(line)
    if 'id' not in msg: continue
    record(msg['method'])
    result = {'rateLimits': {'primary': {'usedPercent': 3}}} if msg['method'] == 'account/rateLimits/read' else {'summary': {'lifetimeTokens': 77}}
    print(json.dumps({'id': msg['id'], 'result': result}), flush=True)
"""

def tool(proc, name, **args):
    proc.stdin.write(json.dumps({'id':1, 'method':'tools/call', 'params':{'name':name, 'arguments':args}}) + '\n')
    proc.stdin.flush()
    assert select.select([proc.stdout], [], [], 4)[0], name
    line = proc.stdout.readline()
    assert line, 'MCP process closed its output'
    reply = json.loads(line)['result']
    assert not reply.get('isError'), reply
    return reply['structuredContent']

def wait(predicate):
    deadline = time.monotonic() + 4
    while time.monotonic() < deadline:
        if predicate(): return
        time.sleep(.02)
    raise AssertionError('timeout')

def clean(proc):
    if proc.poll() is None:
        proc.terminate()
        proc.wait(timeout=4)
    proc.stdin.close()
    proc.stdout.close()
    proc.stderr.close()

class SharedCollectorTests(unittest.TestCase):
    def test_remote_refresh_context_and_failover(self):
        with ExitStack() as guard:
            directory = Path(guard.enter_context(tempfile.TemporaryDirectory()))
            calls = directory / 'calls'
            fake = directory / 'codex'
            fake.write_text(FAKE)
            fake.chmod(0o700)
            env = dict(os.environ, CODEX_STATE_DB=str(directory/'state_5.sqlite'), CODEX_BINARY=str(fake), CODEX_HOME=str(directory), TOKEN_USAGE_MONITOR_HOME=str(directory/'monitor'), CALLS=str(calls), TOKEN_USAGE_MONITOR_POLL_SECONDS='300')
            folder = directory / 'sessions'
            folder.mkdir()
            def append(name, kind, counter=0):
                payload = {'type':kind}
                if kind == 'token_count':
                    payload['info'] = {'last_token_usage':{'total_tokens':counter}, 'model_context_window':10000}
                with (folder/name).open('a') as file:
                    print(json.dumps({'timestamp':'2026-12-03T04:00:00Z', 'type':'event_msg', 'payload':payload}),file=file)
            with sqlite3.connect(directory/'state_5.sqlite') as db:
                db.execute('CREATE TABLE threads(id TEXT, rollout_path TEXT)')
                for name, count in [('a',123),('b',234)]:
                    db.execute('INSERT INTO threads VALUES (?,?)', (name,str(folder/name)))
                    append(name,'token_count',count)
            clients = []
            for i in range(3):
                proc = subprocess.Popen([sys.executable, str(Path(__file__).resolve().parents[1] / "mcp_server.py")], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                clients.append(proc)
                guard.callback(clean,proc)
            def starts():
                return [[int(x) for x in ln.split()[:2]] for ln in calls.read_text().splitlines() if ln.endswith(' start')]
            wait(lambda: calls.exists() and 'account/rateLimits/read' in calls.read_text())
            assert len(starts()) == 1, starts()
            ownerpid, bridge = starts()[0]
            owner = next(p for p in clients if p.pid == ownerpid)
            follower = next(p for p in clients if p!=owner)
            def context(name):
                return tool(follower,'get_task_context_usage',thread_id=name)
            assert tool(follower,'refresh_usage',wait_seconds=2)['status']['connected']
            assert calls.read_text().count('account/rateLimits/read') >= 2
            assert context('a')['tokens']==123 and context('b')['tokens']==234
            append('b','context_compacted')
            state = context('b')
            assert state['error']=='context_reset' and state['tokens'] is None
            append('b','token_count',34)
            assert context('b')['tokens']==34
            owner.kill()
            owner.wait()
            assert tool(follower,'refresh_usage',wait_seconds=2)['status']['connected']
            assert len(starts())==2 and context('b')['tokens']==34
            bridge = starts()[-1][1]
            pause = Path(str(calls)+'.pause')
            pause.touch()
            os.kill(bridge, signal.SIGKILL)
            wait(lambda: len(starts())==3)
            assert tool(follower,'get_monitor_status')['connected'] is False
            pause.unlink()
            wait(lambda: tool(follower,'get_monitor_status')['connected'])
            assert len(starts())==3
