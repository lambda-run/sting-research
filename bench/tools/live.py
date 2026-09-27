#!/usr/bin/env python3
"""Real-provider benchmark. Credentials are read only from the environment.

A loopback streaming relay observes provider usage without changing request bodies.
Direct HTTPS runs separately check native transports. Relay memory excludes TLS;
process-tree memory includes tool subprocesses. No authorization headers are saved.
"""
import argparse, hashlib, http.client, json, os, random, signal, subprocess
import threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from footprint import AGENTS, descendants
from pi_baseline import PiBaseline

ROOT = Path(__file__).resolve().parents[2]
MODEL = 'stealth/space-bunny-alpha'
PROMPT = 'Implement the Median function in stats.go so that `go test ./...` passes. Read the test file first. Do not modify the tests. Run go test yourself to verify before you finish.'
ENV = dict(os.environ)
ENV['PATH'] = '/home/ubuntu/.local/go/bin:/home/ubuntu/.opam/default/bin:/home/ubuntu/.local/share/ponyup/bin:' + ENV['PATH']
for k in ('BAI_API_KEY', 'BAI_URL', 'OPENAI_API_KEY', 'OPENAI_URL', 'HTTP_TRACE'):
    ENV.pop(k, None)
ENV.update(MODEL=MODEL, ZEN_HTTP2='0', ZIG_HTTP2='0', REASONING_EFFORT='')

class Relay:
    def __init__(self, output, observe_request=None, allowed_models=None, observe_response=None, abort_on_disconnect=False):
        self.output = output
        self.rows = []
        self.lock = threading.Lock()
        self.active = 0
        self.abort_on_disconnect = abort_on_disconnect
        self.observe_response = observe_response
        self.observe_request = observe_request
        self.allowed_models = set(allowed_models) if allowed_models is not None else {MODEL}
        self.idle = threading.Event(); self.idle.set()
        owner = self
        class Handler(BaseHTTPRequestHandler):
            protocol_version = 'HTTP/1.1'
            def log_message(self, *args): pass
            def do_POST(self):
                with owner.lock:
                    owner.active += 1; owner.idle.clear()
                start = time.monotonic()
                body = self.rfile.read(int(self.headers.get('Content-Length', '0')))
                req = json.loads(body)
                row = {'model': req.get('model'), 'stream': req.get('stream'), 'request_bytes': len(body),
                       'request_sha256': hashlib.sha256(body).hexdigest(), 'message_count': len(req.get('messages', [])),
                       'tool_results': sum(m.get('role') == 'tool' for m in req.get('messages', []))}
                conn = http.client.HTTPSConnection('openrouter.ai', timeout=120)
                try:
                    if req.get('model') not in owner.allowed_models:
                        raise ValueError('Unexpected model: ' + str(req.get('model')))
                    if owner.observe_request:
                        row['started_monotonic'] = start
                        row['observation'] = owner.observe_request(req)
                    conn.request('POST', '/api/v1/chat/completions', body,
                                 {'Content-Type': 'application/json', 'Authorization': 'Bearer ' + os.environ['OPENROUTER_API_KEY']})
                    response = conn.getresponse()
                    row.update(status=response.status, headers_seconds=time.monotonic()-start,
                               retry_after=response.getheader('Retry-After'))
                    self.send_response(response.status)
                    self.send_header('Content-Type', response.getheader('Content-Type', 'application/json'))
                    if response.getheader('Retry-After'):
                        self.send_header('Retry-After', response.getheader('Retry-After'))
                    self.send_header('Transfer-Encoding', 'chunked')
                    self.send_header('Connection', 'close'); self.end_headers()
                    buffer = b''; chunks = []; disconnected = False
                    while True:
                        chunk = response.read1(8192)
                        if not chunk: break
                        now = time.monotonic()-start
                        row.setdefault('first_byte_seconds', now)
                        chunks.append(chunk); buffer += chunk
                        if not disconnected:
                            try:
                                self.wfile.write(('%x\r\n' % len(chunk)).encode()+chunk+b'\r\n'); self.wfile.flush()
                            except (BrokenPipeError, ConnectionResetError):
                                disconnected = True
                                if owner.abort_on_disconnect: break
                        while b'\n' in buffer:
                            line, buffer = buffer.split(b'\n', 1)
                            if not line.startswith(b'data: '): continue
                            try: event = json.loads(line[6:])
                            except (ValueError, UnicodeDecodeError): continue
                            if event.get('usage'): row['usage'] = event['usage']
                            if event.get('id'): row['generation_id'] = event['id']
                            if event.get('error'): row['provider_error'] = event['error']
                            for c in event.get('choices', []):
                                delta = c.get('delta', {})
                                if any(delta.get(k) for k in ('content', 'reasoning', 'reasoning_content', 'tool_calls')):
                                    row.setdefault('first_delta_seconds', now)
                                if c.get('finish_reason'): row['finish_reason'] = c['finish_reason']
                    raw = b''.join(chunks)
                    if owner.observe_response: owner.observe_response(req, raw, row)
                    if not req.get('stream') or response.status != 200:
                        try:
                            event = json.loads(raw)
                            if event.get('usage'): row['usage'] = event['usage']
                            if event.get('error'): row['provider_error'] = event['error']
                        except ValueError: pass
                    row['response_bytes'] = len(raw)
                    row['client_disconnected'] = disconnected
                    if not disconnected:
                        try: self.wfile.write(b'0\r\n\r\n'); self.wfile.flush()
                        except (BrokenPipeError, ConnectionResetError): pass
                except Exception as e:
                    row['relay_error'] = type(e).__name__ + ': ' + str(e)
                finally:
                    conn.close(); self.close_connection = True
                    row['wall_seconds'] = time.monotonic()-start
                    if owner.observe_request: row['completed_monotonic'] = time.monotonic()
                    with owner.lock:
                        owner.rows.append(row)
                        with owner.output.open('a') as f: f.write(json.dumps(row)+'\n')
                        owner.active -= 1
                        if owner.active == 0: owner.idle.set()
        self.server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        self.server.daemon_threads = True
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = 'http://127.0.0.1:%s/api/v1/chat/completions' % self.server.server_port
    def close(self):
        self.idle.wait(125)
        self.server.shutdown(); self.server.server_close()

def memory(pid):
    rss = pss = agent_pss = tool_pss = 0
    # The measured process is /usr/bin/time; its direct child is the agent.
    try:
        agents={int(p) for p in Path(f'/proc/{pid}/task/{pid}/children').read_text().split()}
    except OSError:
        agents=set()
    for p in descendants(pid):
        try:
            fields = dict((line.split(':', 1)[0], line.split(':', 1)[1].strip()) for line in Path(f'/proc/{p}/smaps_rollup').read_text().splitlines() if ':' in line)
            rss += int(fields.get('Rss', '0').split()[0])
            value=int(fields.get('Pss', '0').split()[0]); pss += value
            if p in agents: agent_pss += value
            elif p != pid: tool_pss += value
        except (OSError, ValueError): pass
    return rss, pss, agent_pss, tool_pss

def command(a, work, n):
    if a.name == 'pi':
        if n != 1: raise ValueError('Upstream Pi baseline supports solo runs only')
        return a.command(MODEL, PROMPT)
    cmd = [str(a.artifact)]
    if a.name not in ('elixir', 'zen'):
        cmd += ['--model' if a.name == 'zig' else '-m', MODEL]
    cmd += ['--stream']
    if n == 1: cmd += ['-C', str(work), PROMPT]
    else: cmd += ['--fleet', str(n), str(work), PROMPT]
    return cmd

def cpu_usage(path):
    """GNU time may leave an empty file when its process group is killed."""
    try:
        user, system, maxrss=path.read_text().splitlines()[-1].split()
        return dict(cpu_user_seconds=float(user),cpu_system_seconds=float(system),
                    max_process_rss_kib=int(maxrss))
    except (ValueError, OSError, IndexError):
        return {}

def run(a, n, mode, label, output):
    d = output / label; d.mkdir(parents=True, exist_ok=False)
    work = d / 'work'
    slots = [work] if n == 1 else [work / f'a{i}' for i in range(1, n+1)]
    for s in slots: subprocess.run(['bash', str(ROOT/'bench/seed.sh'), str(s)], check=True, stdout=subprocess.DEVNULL)
    relay = Relay(d/'requests.jsonl') if mode == 'relay' else None
    env = dict(ENV, OPENROUTER_URL=relay.url if relay else 'https://openrouter.ai/api/v1/chat/completions')
    if relay: env['OPENROUTER_API_KEY'] = 'local-benchmark-relay'
    if a.name == 'pi': a.prepare(d, env, MODEL)
    cmd = command(a, work, n)
    peak_rss = peak_pss = peak_agent_pss = peak_tool_pss = samples = 0; started = time.monotonic(); timed_out = False
    with (d/'out.txt').open('w') as log:
        p = subprocess.Popen(['/usr/bin/time', '-f', '%U %S %M', '-o', str(d/'time.txt'), *cmd], cwd=work if a.name == 'pi' else None, env=env, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        while p.poll() is None:
            if time.monotonic()-started > 240:
                timed_out = True; os.killpg(p.pid, signal.SIGKILL); p.wait(); break
            rss, pss, agent_pss, tool_pss = memory(p.pid)
            peak_rss=max(peak_rss, rss); peak_pss=max(peak_pss, pss); samples += 1
            peak_agent_pss=max(peak_agent_pss, agent_pss); peak_tool_pss=max(peak_tool_pss, tool_pss)
            time.sleep(.05)
    wall = time.monotonic()-started
    if relay: relay.close()
    verifies=[]
    for s in slots:
        if (s/'agent.log').exists():
            (d/f'agent-{s.name}.txt').write_bytes((s/'agent.log').read_bytes())
        intact = (s/'stats_test.go').read_bytes() == (ROOT/'bench/fixtures/median/stats_test.go').read_bytes()
        # Execute the canonical tests from a separate directory so changing local
        # go.mod or adding files cannot turn verification into a false pass.
        v = d/'verification'/s.name; v.mkdir(parents=True)
        for file in ('stats.go',): (v/file).write_bytes((s/file).read_bytes())
        (v/'stats_test.go').write_bytes((ROOT/'bench/fixtures/median/stats_test.go').read_bytes())
        (v/'go.mod').write_text('module task\n\ngo 1.21\n')
        try:
            t=subprocess.run(['go','test','-count=1','-v','./...'],cwd=v,env=ENV,capture_output=True,text=True,timeout=60)
            (v/'test.txt').write_text(t.stdout+t.stderr); rc=t.returncode
        except subprocess.TimeoutExpired: rc=124
        slot_exit = (s/'exit').read_text().strip() if (s/'exit').exists() else None
        verifies.append({'slot':s.name,'test_exit':rc,'tests_unchanged':intact,'agent_exit':slot_exit,
                         'pass':rc==0 and intact and (p.returncode==0 if n==1 else slot_exit=='0')})
    row={'agent':a.name,'n':n,'mode':mode,'label':label,'command':cmd,'exit':p.returncode,'timeout':timed_out,
         'wall_seconds':wall,'peak_tree_rss_kib':peak_rss,'peak_tree_pss_kib':peak_pss,'memory_samples':samples,
         'peak_agent_pss_kib':peak_agent_pss,'peak_tool_pss_kib':peak_tool_pss,
         'verified':sum(v['pass'] for v in verifies),'verification':verifies,'artifact_bytes':a.artifact.stat().st_size,
         'artifact_sha256':hashlib.sha256(a.artifact.read_bytes()).hexdigest()}
    if a.name == 'pi': row['baseline'] = a.provenance()
    row.update(cpu_usage(d/'time.txt'))
    if relay:
        rs=relay.rows
        row.update(requests=len(rs),http_429=sum(r.get('status')==429 for r in rs),
                   http_errors=sum(r.get('status',599)>=400 for r in rs),
                   usage_responses=sum('usage' in r for r in rs),
                   prompt_tokens=sum(r.get('usage',{}).get('prompt_tokens',0) or 0 for r in rs),
                   completion_tokens=sum(r.get('usage',{}).get('completion_tokens',0) or 0 for r in rs),
                   cost=sum(r.get('usage',{}).get('cost',0) or 0 for r in rs),
                   first_delta_seconds=[r['first_delta_seconds'] for r in rs if 'first_delta_seconds' in r])
    (d/'result.json').write_text(json.dumps(row,indent=2)+'\n')
    with (output/'results.jsonl').open('a') as f: f.write(json.dumps(row)+'\n')
    print(json.dumps({k:row[k] for k in ('label','verified','n','wall_seconds','exit')}),flush=True)
    return row

def run_jobs(jobs, output):
    """Run or load selected jobs and return the process exit status."""
    verification_failed = False
    for a,n,mode,label in jobs:
        result = output / label / 'result.json'
        if result.exists():
            row = json.loads(result.read_text())
        else:
            row = run(a,n,mode,label,output)
        if row.get('http_429',0):
            print('Stopping this stage after provider throttling; no saturation claim.',flush=True); return 2
        if row.get('verified') != n:
            verification_failed = True
    return 1 if verification_failed else 0

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output',type=Path,required=True)
    parser.add_argument('--stage',choices=['direct','solo','fleet'],required=True)
    parser.add_argument('--agents',nargs='+',help='Default: all eleven for solo/direct; native agents for fleets')
    parser.add_argument('--repeats',type=int,default=3)
    args=parser.parse_args(); out=args.output.resolve(); out.mkdir(parents=True,exist_ok=True)
    available = [*AGENTS, PiBaseline()]
    if args.agents is None:
        args.agents = [a.name for a in (AGENTS if args.stage == 'fleet' else available)]
    unknown=set(args.agents)-{a.name for a in available}
    if unknown: parser.error('Unknown agents: '+', '.join(sorted(unknown)))
    if args.repeats < 1: parser.error('--repeats must be positive')
    agents=[a for a in available if a.name in args.agents]
    if args.stage == 'fleet' and 'pi' in args.agents:
        parser.error('Pi is a solo baseline; it has no equivalent native fleet mode')
    for a in agents:
        if not a.artifact.exists(): parser.error(f'Missing {a.name} artifact: {a.artifact}')
    if not os.environ.get('OPENROUTER_API_KEY'): parser.error('OPENROUTER_API_KEY is required')
    jobs=[]
    if args.stage=='direct': jobs=[(a,1,'direct',f'direct-{a.name}') for a in agents]
    if args.stage=='solo': jobs=[(a,1,'relay',f'solo-{a.name}-{i}') for i in range(1,args.repeats+1) for a in agents]
    if args.stage=='fleet':
        jobs=[(a,n,'relay',f'fleet-{a.name}-{n}') for n in (4,12) for a in agents if a.name!='zig' and (n==4 or a.name in ('zen','go','rust'))]
    if args.stage != 'fleet': random.Random(20260924).shuffle(jobs)
    return run_jobs(jobs, out)
if __name__=='__main__': raise SystemExit(main())
