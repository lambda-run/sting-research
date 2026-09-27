#!/usr/bin/env python3
"""Exercise native JSON events, RPC and SDKs against real OpenRouter responses."""
import argparse
import hashlib
import json
import os
import selectors
import shlex
import signal
import subprocess
import time
from pathlib import Path
from live import ENV, ROOT, Relay
from feature_live import BINARIES

MODEL = 'openai/gpt-4.1-mini'
SDK = {'c': 'bench/agent-c/build/sdk_host', 'rust': 'bench/agent-rs/target/release/examples/sdk_host',
       'go': 'bench/agent-go/build/sdk-host', 'zen': 'bench/agent-zen/build/agent-zen-sdk-host'}
SOURCE = {'c': 'bench/agent-c', 'rust': 'bench/agent-rs', 'go': 'bench/agent-go', 'zen': 'bench/agent-zen'}

def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()

def source_hashes(name):
    root = ROOT / SOURCE[name]
    return {str(p.relative_to(ROOT)): digest(p) for p in sorted(root.rglob('*'))
            if p.is_file() and not {'build', 'target', '__pycache__', '.git'}.intersection(p.relative_to(root).parts)
            and (p.suffix in {'.c', '.h', '.rs', '.go', '.zen', '.toml', '.lock'} or p.name in {'Makefile', 'go.mod', 'go.sum'})}

class Process:
    def __init__(self, command, env, directory, stage):
        self.stage = stage
        self.directory = directory
        self.command = command
        self.p = subprocess.Popen(command, env=env, cwd=ROOT, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.p.stdout, selectors.EVENT_READ, 'stdout')
        self.selector.register(self.p.stderr, selectors.EVENT_READ, 'stderr')
        self.raw = {'stdout': bytearray(), 'stderr': bytearray()}
        self.chunks = []
        self.frames = []
        self.parse_errors = []
        self.pending = bytearray()
        self.started = time.monotonic()
        self.failure = None
        self.stdin_open_at_exit = False

    def send(self, value):
        payload = value if isinstance(value, str) else json.dumps(value)
        self.p.stdin.write((payload + '\n').encode())
        self.p.stdin.flush()

    def pump(self, wait=.05):
        for key, _ in self.selector.select(wait):
            chunk = os.read(key.fileobj.fileno(), 65536)
            if not chunk:
                self.selector.unregister(key.fileobj)
                continue
            kind = key.data
            self.chunks.append({'stream': kind, 'offset': len(self.raw[kind]), 'bytes': len(chunk), 'monotonic': time.monotonic()})
            self.raw[kind].extend(chunk)
            if kind == 'stdout':
                self.pending.extend(chunk)
                while b'\n' in self.pending:
                    line, _, rest = self.pending.partition(b'\n')
                    self.pending = bytearray(rest)
                    try:
                        frame = json.loads(line)
                        if not isinstance(frame, dict):
                            raise ValueError('stdout JSON frame is not an object')
                        self.frames.append(frame)
                    except (ValueError, UnicodeDecodeError) as error:
                        self.parse_errors.append(str(error) + ': ' + repr(bytes(line[:160])))
        if self.p.poll() is not None:
            self.stdin_open_at_exit = not self.p.stdin.closed

    def response(self, request_id):
        return next((f for f in self.frames if f.get('type') == 'response' and f.get('id') == request_id), None)

    def end(self, request_id):
        return next((f for f in self.frames if f.get('type') == 'turn_end' and f.get('request_id') == request_id), None)

    def finish(self, deadline=120):
        try:
            while self.selector.get_map() or self.p.poll() is None:
                if time.monotonic() - self.started > deadline:
                    raise TimeoutError(self.stage + ' deadline')
                self.pump()
            self.p.wait(timeout=5)
        except Exception as error:
            self.fail(error)
        finally:
            self.record()

    def fail(self, error):
        self.failure = type(error).__name__ + ': ' + str(error)
        try:
            os.killpg(self.p.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        self.p.wait(timeout=5)
        for _ in range(10):
            if not self.selector.get_map():
                break
            self.pump(.01)

    def record(self):
        if self.pending:
            self.parse_errors.append('stdout ended without newline: ' + repr(bytes(self.pending[:160])))
        self.selector.close()
        if not self.p.stdin.closed:
            self.p.stdin.close()
        for stream, raw in self.raw.items():
            (self.directory / f'{self.stage}.{stream}').write_bytes(raw)
        (self.directory / f'{self.stage}.frames.json').write_text(json.dumps(self.frames, indent=2) + '\n')
        (self.directory / f'{self.stage}.chunks.json').write_text(json.dumps(self.chunks, indent=2) + '\n')
        result = {'command': self.command, 'exit': self.p.returncode, 'failure': self.failure,
                  'parse_errors': self.parse_errors, 'stdin_open_at_exit': self.stdin_open_at_exit}
        (self.directory / f'{self.stage}.invocation.json').write_text(json.dumps(result, indent=2) + '\n')

def lifecycle_checks(frames, request_id=None):
    events = [f for f in frames if f.get('type') != 'response']
    seq = [e.get('seq') for e in events]
    groups = {}
    required_fields = True
    for event in events:
        rid = event.get('request_id')
        if not isinstance(rid, str) or not rid:
            required_fields = False
        groups.setdefault(rid, []).append(event)
        kind = event.get('type')
        if kind == 'text_delta':
            required_fields &= isinstance(event.get('text'), str)
        elif kind == 'tool_start':
            required_fields &= all(isinstance(event.get(k), str) and bool(event[k]) for k in ('tool_call_id', 'name', 'arguments'))
            try:
                json.loads(event.get('arguments'))
            except (ValueError, TypeError):
                required_fields = False
        elif kind == 'tool_end':
            required_fields &= all(isinstance(event.get(k), str) for k in ('tool_call_id', 'name', 'output'))
        elif kind == 'turn_end':
            required_fields &= event.get('status') in ('completed', 'cancelled', 'error') and isinstance(event.get('text'), str)
    settled = bool(groups)
    pairs = True
    for group in groups.values():
        settled &= sum(e.get('type') == 'turn_start' for e in group) == 1 and sum(e.get('type') == 'turn_end' for e in group) == 1
        pending = {}
        for event in group:
            kind = event.get('type')
            if kind == 'tool_start':
                cid = event.get('tool_call_id')
                if cid in pending:
                    pairs = False
                pending[cid] = event.get('name')
            elif kind == 'tool_end':
                if pending.pop(event.get('tool_call_id'), None) != event.get('name'):
                    pairs = False
        pairs &= not pending
    return {'events_present': bool(events), 'sequence_increasing': bool(seq) and all(type(x) is int for x in seq) and all(a < b for a, b in zip(seq, seq[1:])),
            'event_fields': bool(required_fields), 'one_end_per_start': bool(settled), 'tool_event_pairs': bool(pairs),
            'request_ids': request_id is None or set(groups) == {request_id}}

def immediate_rpc(base, env, directory, token):
    """Real endpoint session with controls piped before the worker can warm up."""
    proc = Process(base + ['--rpc'], env, directory, 'immediate_rpc')
    stage = 'steer'
    def batch(frames):
        proc.send('\n'.join(json.dumps(frame) for frame in frames))
    try:
        batch([
            {'id': 'early1', 'method': 'prompt', 'text': 'Do not call tools. Reply INITIAL_' + token},
            {'id': 'early-state1', 'method': 'state'},
            {'id': 'early-steer', 'method': 'steer', 'text': 'Do not call tools. Reply exactly EARLY_STEER_' + token},
        ])
        while proc.selector.get_map() or proc.p.poll() is None:
            if time.monotonic() - proc.started > 60:
                raise TimeoutError('immediate-control RPC stage ' + stage)
            proc.pump()
            if stage == 'steer' and proc.end('early1'):
                # Cancellation may precede the provider call. This verifies
                # scheduler/control publication, while early1/recovery still
                # use real OpenRouter; no response is mocked or synthesized.
                batch([
                    {'id': 'early2', 'method': 'prompt', 'text': 'Do not call tools. Write 500 numbered garden sentences.'},
                    {'id': 'early-state2', 'method': 'state'},
                    {'id': 'early-cancel', 'method': 'cancel'},
                    {'id': 'early-recovery', 'method': 'followup', 'text': 'Do not call tools. Reply exactly EARLY_RECOVERED_' + token},
                    {'id': 'early-quit', 'method': 'quit'},
                ])
                stage = 'drain'
        proc.p.wait(timeout=5)
    except Exception as error:
        proc.fail(error)
    finally:
        proc.record()
    ids = ['early1', 'early-state1', 'early-steer', 'early2', 'early-state2', 'early-cancel', 'early-recovery', 'early-quit']
    checks = {'immediate_' + k: v for k, v in lifecycle_checks(proc.frames).items()}
    checks.update(
        immediate_exit=proc.p.returncode == 0 and proc.failure is None and stage == 'drain',
        immediate_quit_open_stdin=proc.stdin_open_at_exit and proc.p.returncode == 0,
        immediate_clean_stdout=not proc.parse_errors,
        immediate_controls_acknowledged=all(proc.response(i) and proc.response(i).get('ok') is True for i in ids),
        immediate_states_busy=all((proc.response(i) or {}).get('state', {}).get('busy') is True for i in ('early-state1', 'early-state2')),
        immediate_steering_applied=bool(proc.end('early1')) and 'EARLY_STEER_' + token in proc.end('early1').get('text', ''),
        immediate_cancelled=bool(proc.end('early2')) and proc.end('early2').get('status') == 'cancelled',
        immediate_recovered=bool(proc.end('early-recovery')) and 'EARLY_RECOVERED_' + token in proc.end('early-recovery').get('text', ''),
    )
    return proc, checks


def run(name, output, immediate=False):
    directory = output / name
    directory.mkdir(parents=True, exist_ok=False)
    (directory / 'harness.py').write_bytes(Path(__file__).read_bytes())
    work = directory / 'work'
    work.mkdir()
    token = os.urandom(6).hex()
    binary = ROOT / BINARIES[name]
    sdk = ROOT / SDK[name]
    artifacts = {str(path.relative_to(ROOT)): {'sha256': digest(path), 'bytes': path.stat().st_size} for path in (binary, sdk)}
    sources = source_hashes(name)
    current = {'stage': ''}
    def observe(request):
        users = [str(m.get('content', '')) for m in request.get('messages', []) if m.get('role') == 'user']
        return {'stage': current['stage'], 'last_user': users[-1] if users else '',
                'steering_in_history': any('STEERED_' + token in u for u in users),
                'tool_names': [t.get('function', {}).get('name') for t in request.get('tools', [])]}
    relay = Relay(directory / 'requests.jsonl', observe_request=observe, allowed_models=[MODEL], abort_on_disconnect=True)
    env = dict(ENV, MODEL=MODEL, OPENROUTER_URL=relay.url, OPENROUTER_API_KEY='local-benchmark-relay')
    base = [str(binary)] + ([] if name == 'zen' else ['-m', MODEL]) + ['-C', str(work)]
    checks = {}
    timings = {}
    invocations = []
    try:
        current['stage'] = 'json'
        marker = 'JSON_OK_' + token
        prompt = f'Use the write tool to create json-result.txt containing exactly {marker}. Then reply exactly {marker}. Do not use bash.'
        proc = Process(base + ['--json', prompt], env, directory, 'json')
        proc.p.stdin.close()
        proc.finish()
        invocations.append(proc)
        checks.update({'json_' + k: v for k, v in lifecycle_checks(proc.frames, 'cli').items()})
        checks.update(json_exit=proc.p.returncode == 0 and proc.failure is None,
                      json_clean_stdout=not proc.parse_errors,
                      json_tool_side_effect=(work / 'json-result.txt').exists() and (work / 'json-result.txt').read_text().strip() == marker,
                      json_tool_events=any(f.get('type') == 'tool_start' and f.get('name') == 'write' for f in proc.frames),
                      json_text_deltas=any(f.get('type') == 'text_delta' and f.get('text') for f in proc.frames),
                      json_final=bool(proc.end('cli')) and proc.end('cli').get('status') == 'completed' and marker in proc.end('cli').get('text', ''))

        current['stage'] = 'rpc'
        session = directory / 'rpc-session.json'
        rpc = Process(base + ['--session', str(session), '--rpc'], env, directory, 'rpc')
        invocations.append(rpc)
        stage = 'initial'
        try:
            rpc.send('{"id":')
            rpc.send({'id': 'state0', 'method': 'state'})
            rpc.send({'id': 'p1', 'method': 'prompt', 'text': "Use bash once to run exactly: printf 'ACTIVE' > rpc-active.txt; sleep 2; printf 'DONE' > rpc-first.txt. Then reply INITIAL_DONE. Do not call any further tools."})
            while rpc.selector.get_map() or rpc.p.poll() is None:
                if time.monotonic() - rpc.started > 180:
                    raise TimeoutError('RPC stage ' + stage)
                rpc.pump()
                now = time.monotonic()
                if stage == 'initial' and (work / 'rpc-active.txt').exists():
                    rpc.send({'id': 'q1', 'method': 'followup', 'text': 'Do not call tools. Reply exactly FOLLOWUP_' + token})
                    rpc.send({'id': 's1', 'method': 'steer', 'text': 'Do not call more tools. Reply exactly STEERED_' + token})
                    rpc.send({'id': 'busy', 'method': 'state'})
                    stage = 'queue'
                elif stage == 'queue' and rpc.end('p1') and rpc.end('q1'):
                    rpc.send({'id': 'p2', 'method': 'prompt', 'text': "Use bash once to run exactly: printf 'READY' > rpc-cancel-ready.txt; sleep 15; printf 'BAD' > rpc-delayed-bad.txt. Then reply LATE_DONE."})
                    stage = 'shell'
                elif stage == 'shell' and (work / 'rpc-cancel-ready.txt').exists():
                    timings['shell_cancel_sent'] = now
                    rpc.send({'id': 'c2', 'method': 'cancel'})
                    rpc.send({'id': 'r2', 'method': 'followup', 'text': 'Do not call tools. Reply exactly RECOVERED_' + token})
                    stage = 'shell_recovery'
                elif stage == 'shell_recovery' and rpc.end('p2') and rpc.end('r2'):
                    timings['shell_recovered'] = now
                    rpc.send({'id': 'p3', 'method': 'prompt', 'text': 'Do not use tools. Write exactly 500 numbered short sentences describing a garden. Start immediately with 1. MODEL_STREAM_START_' + token + '. Continue through sentence 500.'})
                    stage = 'http'
                elif stage == 'http' and any(f.get('type') == 'text_delta' and f.get('request_id') == 'p3' and f.get('text') for f in rpc.frames):
                    timings['http_cancel_sent'] = now
                    rpc.send({'id': 'c3', 'method': 'cancel'})
                    rpc.send({'id': 'r3', 'method': 'followup', 'text': 'Do not call tools. Reply exactly HTTP_RECOVERED_' + token})
                    stage = 'http_recovery'
                elif stage == 'http_recovery' and rpc.end('p3') and rpc.end('r3'):
                    timings['http_recovered'] = now
                    rpc.send({'id': 'quit', 'method': 'quit'})
                    stage = 'done'
            rpc.p.wait(timeout=5)
        except Exception as error:
            rpc.fail(error)
        finally:
            rpc.record()
        checks.update({'rpc_' + k: v for k, v in lifecycle_checks(rpc.frames).items()})
        expected_responses = ['state0', 'p1', 'q1', 's1', 'busy', 'p2', 'c2', 'r2', 'p3', 'c3', 'r3', 'quit']
        state0 = rpc.response('state0') or {}
        busy = (rpc.response('busy') or {}).get('state', {})
        checks.update(rpc_exit=rpc.p.returncode == 0 and rpc.failure is None and stage == 'done',
                      rpc_clean_stdout=not rpc.parse_errors,
                      rpc_acknowledgments=all(rpc.response(i) and rpc.response(i).get('ok') is True for i in expected_responses),
                      rpc_malformed_recovers=any(f.get('type') == 'response' and f.get('ok') is False for f in rpc.frames) and state0.get('ok') is True,
                      rpc_idle_state=state0.get('state', {}).get('busy') is False and state0.get('state', {}).get('model') == MODEL,
                      rpc_busy_queue=busy.get('busy') is True and type(busy.get('queued')) is int and busy.get('queued') >= 1,
                      rpc_tool_side_effect=(work / 'rpc-first.txt').exists() and (work / 'rpc-first.txt').read_text() == 'DONE',
                      rpc_steering=bool(rpc.end('p1')) and 'STEERED_' + token in rpc.end('p1').get('text', ''),
                      rpc_followup=bool(rpc.end('q1')) and 'FOLLOWUP_' + token in rpc.end('q1').get('text', ''),
                      rpc_queue_order=bool(rpc.end('p1')) and any(f.get('type') == 'turn_start' and f.get('request_id') == 'q1' and f.get('seq', -1) > rpc.end('p1').get('seq', 0) for f in rpc.frames),
                      rpc_shell_cancelled=bool(rpc.end('p2')) and rpc.end('p2').get('status') == 'cancelled',
                      rpc_after_cancel=bool(rpc.end('r2')) and 'RECOVERED_' + token in rpc.end('r2').get('text', ''),
                      rpc_http_cancelled=bool(rpc.end('p3')) and rpc.end('p3').get('status') == 'cancelled',
                      rpc_after_http_cancel=bool(rpc.end('r3')) and 'HTTP_RECOVERED_' + token in rpc.end('r3').get('text', ''),
                      rpc_quit_open_stdin=rpc.stdin_open_at_exit and rpc.p.returncode == 0 and stage == 'done')

        current['stage'] = 'sdk'
        marker = 'SDK_OK_' + token
        prompt = f'Use the write tool to create sdk-result.txt containing exactly {marker}. Then reply exactly {marker}. Do not use bash.'
        sdk_command = [str(sdk)] + (['-C'] if name == 'zen' else []) + [str(work)] + ([] if name in ('c', 'zen') else [MODEL]) + [prompt]
        proc = Process(sdk_command, env, directory, 'sdk')
        proc.p.stdin.close()
        proc.finish()
        invocations.append(proc)
        checks.update({'sdk_' + k: v for k, v in lifecycle_checks(proc.frames).items()})
        ends = [f for f in proc.frames if f.get('type') == 'turn_end']
        checks.update(sdk_exit_disposed=proc.p.returncode == 0 and proc.failure is None,
                      sdk_clean_stdout=not proc.parse_errors,
                      sdk_tool_side_effect=(work / 'sdk-result.txt').exists() and (work / 'sdk-result.txt').read_text().strip() == marker,
                      sdk_tool_events=any(f.get('type') == 'tool_start' and f.get('name') == 'write' for f in proc.frames),
                      sdk_final=len(ends) == 1 and ends[0].get('status') == 'completed' and marker in ends[0].get('text', ''))
        if immediate:
            current['stage'] = 'immediate_rpc'
            proc, extra = immediate_rpc(base, env, directory, token)
            invocations.append(proc)
            checks.update(extra)
    finally:
        relay.close()
    if 'shell_cancel_sent' in timings:
        remaining = timings['shell_cancel_sent'] + 16 - time.monotonic()
        if remaining > 0:
            time.sleep(remaining)
    rows = relay.rows
    recovery = [r for r in rows if 'RECOVERED_' + token in r.get('observation', {}).get('last_user', '') and 'HTTP_RECOVERED_' not in r.get('observation', {}).get('last_user', '')]
    http_recovery = [r for r in rows if 'HTTP_RECOVERED_' + token in r.get('observation', {}).get('last_user', '')]
    checks.update(rpc_no_delayed_effect='shell_cancel_sent' in timings and not (work / 'rpc-delayed-bad.txt').exists(),
                  rpc_shell_cancel_prompt=bool(recovery) and min(r['started_monotonic'] for r in recovery) - timings.get('shell_cancel_sent', -1e9) < 3,
                  rpc_http_cancel_prompt=bool(http_recovery) and min(r['started_monotonic'] for r in http_recovery) - timings.get('http_cancel_sent', -1e9) < 3,
                  rpc_http_disconnected=any(r.get('client_disconnected') for r in rows),
                  real_provider=bool(rows) and all(r.get('status') == 200 and not r.get('relay_error') and not r.get('provider_error') for r in rows),
                  each_mode_live=all(any(r.get('observation', {}).get('stage') == stage for r in rows) for stage in ('json', 'rpc', 'sdk')),
                  artifacts_unchanged=all(digest(ROOT / p) == a['sha256'] for p, a in artifacts.items()),
                  sources_unchanged=source_hashes(name) == sources,
                  no_config_credentials=all(b'local-benchmark-relay' not in p.raw['stdout'] and os.environ['OPENROUTER_API_KEY'].encode() not in p.raw['stdout'] for p in invocations))
    result = {'agent': name, 'model': MODEL, 'checks': checks, 'passed': sum(checks.values()), 'total': len(checks),
              'artifacts': artifacts, 'source_sha256': sources, 'harness_sha256': digest(Path(__file__)),
              'request_count': len(rows), 'timings': timings, 'failures': [p.failure for p in invocations if p.failure]}
    (directory / 'result.json').write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps({'agent': name, 'passed': result['passed'], 'total': result['total'], 'failed': [k for k, v in checks.items() if not v], 'failures': result['failures']}), flush=True)
    return result

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--agents', nargs='+', choices=BINARIES, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--zen-sdk', type=Path)
    parser.add_argument('--immediate-control', action='store_true', help='also pipe prompt/state/steer/cancel without waiting for worker startup')
    args = parser.parse_args()
    if args.zen_sdk:
        SDK['zen'] = str(args.zen_sdk.resolve())
    credentials = ROOT / '.env.openrouter'
    if credentials.exists():
        for line in credentials.read_text().splitlines():
            line = line.removeprefix('export ').strip()
            if line.startswith('OPENROUTER_API_KEY='):
                os.environ['OPENROUTER_API_KEY'] = shlex.split(line.split('=', 1)[1])[0]
    if not os.environ.get('OPENROUTER_API_KEY'):
        raise SystemExit('OPENROUTER_API_KEY required')
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    results = [run(name, output, immediate=args.immediate_control) for name in args.agents]
    return 0 if all(all(r['checks'].values()) for r in results) else 1

if __name__ == '__main__':
    raise SystemExit(main())
