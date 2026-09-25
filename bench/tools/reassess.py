#!/usr/bin/env python3
"""Run the offline build, conformance, and resource checks. No provider credentials are used."""
import os,json,subprocess,time,concurrent.futures,signal
from pathlib import Path
R=Path(__file__).resolve().parents[2]; O=R/'bench/runs/reassessment'
env=dict(os.environ); env['PATH']='/home/ubuntu/.local/go/bin:/usr/local/go/bin:/home/ubuntu/.opam/default/bin:/home/ubuntu/.local/share/ponyup/bin:/home/ubuntu/.local/opt/zig-x86_64-linux-0.16.0:'+env['PATH']; env['OPAM_SWITCH_PREFIX']='/home/ubuntu/.opam/default'
commands={
'go':('agent-go','go test ./... && go build -trimpath -ldflags="-s -w" -o minagent2 .'),
'rust':('agent-rs','cargo test --locked --offline && cargo build --release --locked --offline'),
'c':('agent-c','make test && make release'),
'nim':('agent-nim','nim c -r --threads:on -d:ssl --hints:off tests.nim && bash build.sh'),
'ocaml':('agent-ml','dune runtest --force && dune build --profile release main.exe && cp _build/default/main.exe minagent-ml'),
'elixir':('agent-ex','mix test && mix compile --warnings-as-errors && mix escript.build'),
'erlang':('agent-erl','./minagent-erl --selftest'),
'pony':('agent-pony','corral run -- ponyc -Dopenssl_3.0.x test -o bin && ./bin/test && corral run -- ponyc -Dopenssl_3.0.x minagent-pony -o bin'),
'zig':('agent-zig','zig build test && zig build'),
'zen':('agent-zen','/home/ubuntu/zenc/zen build .'),
}
def build(item):
 name,(directory,cmd)=item; start=time.monotonic()
 try:
  p=subprocess.run(['bash','-c',cmd],cwd=R/'bench'/directory,env=env,capture_output=True,text=True,timeout=300); rc=p.returncode; output=p.stdout+p.stderr
 except subprocess.TimeoutExpired as e: rc=124; output=str(e)
 (O/f'build-{name}.txt').write_text(output)
 row={'agent':name,'command':cmd,'cwd':f'bench/{directory}','exit':rc,'seconds':round(time.monotonic()-start,2)}
 print(json.dumps(row),flush=True); return row

def run_log(name, cmd, timeout=300, cwd=R):
 start=time.monotonic()
 try:
  p=subprocess.run(cmd,cwd=cwd,env=env,capture_output=True,text=True,timeout=timeout)
  rc=p.returncode; output=p.stdout+p.stderr
 except subprocess.TimeoutExpired as e:
  rc=124; output=str(e)
 (O/f'{name}.txt').write_text(output)
 row={'command':cmd,'exit':rc,'seconds':round(time.monotonic()-start,2)}
 print(name,rc,flush=True)
 return row

def main():
 global O
 import argparse,sys
 sys.path.insert(0,str(R/'bench/tools'))
 from footprint import AGENTS
 parser=argparse.ArgumentParser(description='Offline reassessment with installed toolchains; choose an explicit evidence directory.')
 parser.add_argument('stage',choices=['build','gates','profile','fleet'])
 parser.add_argument('--output', type=Path, required=True)
 args=parser.parse_args()
 O=args.output.resolve(); O.mkdir(parents=True, exist_ok=True)
 rows={}
 if args.stage=='build':
  with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
   rows=list(pool.map(build,commands.items()))
 elif args.stage=='gates':
  import tempfile,gzip
  reference=R/'bench/conformance/cap-audit-reference'
  reference.mkdir(exist_ok=True)
  reference_file=O/'reference.json.gz'
  if not reference_file.exists(): reference_file=R/'docs/evidence/2026-09-17/reference.json.gz'
  for i,request in enumerate(json.loads(gzip.decompress(reference_file.read_bytes()))):
   (reference/f'req-{i:02d}.json').write_text(json.dumps(request))
  with tempfile.TemporaryDirectory() as scratch:
   rows['zen-unit']=run_log('zen-unit',[str(R/'bench/agent-zen/build/agent-zen-test'),scratch])
  for a in AGENTS:
   cmd=[str(a.artifact)]
   rows[a.name]={}
   rows[a.name]['check']=run_log('check-'+a.name,['bash','bench/conformance/check.sh','audit-'+a.name,*cmd])
   rows[a.name]['diff']=run_log('diff-'+a.name,['python3','bench/conformance/diff.py',str(reference),'bench/conformance/cap-audit-'+a.name])
   rows[a.name]['validate']=run_log('validate-'+a.name,['python3','bench/conformance/validate.py','audit-'+a.name,*cmd])
  rows['purity']=run_log('purity',['bash','bench/conformance/purity.sh'])
  rows['features']=run_log('features',['python3','bench/conformance/complete.py'],timeout=900)
 elif args.stage=='profile':
  rows=run_log('footprint',['python3','bench/tools/footprint.py','--runs','3','--json'],timeout=900)
 elif args.stage=='fleet':
  import tempfile,socket
  for a in AGENTS:
   if a.name=='zig': continue
   rows[a.name]=[]
   for rep in range(3):
    with tempfile.TemporaryDirectory() as scratch:
     work=Path(scratch)/'fleet'; work.mkdir()
     # Seed each slot so read/edit actually execute on the benchmark task.
     for i in range(1,51):
      subprocess.run(['bash',str(R/'bench/seed.sh'),str(work/f'a{i}')],check=True,stdout=subprocess.DEVNULL,env=env)
     sock=socket.socket(); sock.bind(('127.0.0.1',0)); port=sock.getsockname()[1]; sock.close()
     with open(O/f'fleet-{a.name}-{rep}-mock.txt','w') as log:
      server=subprocess.Popen(['python3',str(R/'bench/conformance/fleetmock.py'),str(port),scratch],stdout=log,stderr=log,env=env)
      try:
       time.sleep(.4)
       local=dict(env,OPENROUTER_URL=f'http://127.0.0.1:{port}',OPENROUTER_API_KEY='offline-dummy')
       timing=Path(scratch)/'time.txt'
       cmd=['/usr/bin/time','-f','%e %M','-o',str(timing),str(a.artifact),'--fleet','50',str(work),'fleet reassessment']
       p=subprocess.Popen(cmd,env=local,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,start_new_session=True)
       try:
        stdout,stderr=p.communicate(timeout=180)
       except subprocess.TimeoutExpired:
        os.killpg(p.pid,signal.SIGKILL)
        stdout,stderr=p.communicate()
        (O/f'fleet-{a.name}-{rep}.txt').write_text(stdout+stderr)
        raise
       (O/f'fleet-{a.name}-{rep}.txt').write_text(stdout+stderr)
       wall,rss=timing.read_text().strip().splitlines()[-1].split()
       exits=sum((work/f'a{i}/exit').is_file() and (work/f'a{i}/exit').read_text().strip()=='0' for i in range(1,51))
       markers=sum((work/f'a{i}/marker.txt').is_file() and (work/f'a{i}/marker.txt').read_text()=='conformance' for i in range(1,51))
       edits=sum('still not implemented' in (work/f'a{i}/stats.go').read_text() for i in range(1,51))
       row={'exit':p.returncode,'wall_s':float(wall),'max_rss_kib':int(rss),'slots_ok':exits,'markers_ok':markers,'edits_ok':edits}
      except subprocess.TimeoutExpired:
       row={'exit':124}
      finally:
       server.terminate(); server.wait()
     rows[a.name].append(row); print(a.name,rep,row,flush=True)
 filename = 'builds.json' if args.stage == 'build' else args.stage+'.json'
 (O/filename).write_text(json.dumps(rows,indent=2)+'\n')
 if args.stage == 'build':
  return int(any(row['exit'] != 0 for row in rows))
 if args.stage == 'profile':
  return int(rows['exit'] != 0)
 if args.stage == 'fleet':
  return int(any(r.get('exit') != 0 or any(r.get(k) != 50 for k in ('slots_ok','markers_ok','edits_ok')) for runs in rows.values() for r in runs))
 # Zig's documented default-wire mismatch is an expected failure.
 return int(any(result['exit'] != (1 if name == 'zig' and gate == 'diff' else 0)
                for name, checks in rows.items()
                for gate, result in (checks.items() if 'exit' not in checks else [('probe', checks)])))

if __name__=='__main__': raise SystemExit(main())
