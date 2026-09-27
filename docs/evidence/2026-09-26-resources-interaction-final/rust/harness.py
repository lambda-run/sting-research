#!/usr/bin/env python3
"""Drive native steering, followups and cancellation through real OpenRouter."""
import argparse, hashlib, json, os, re, selectors, shlex, signal, subprocess, time
from pathlib import Path
from live import ROOT, MODEL, ENV, Relay
from feature_live import BINARIES
CONTROL_MODEL="openai/gpt-4.1-mini"

def digest(p):return hashlib.sha256(p.read_bytes()).hexdigest()
def run(name,output):
 d=output/name;d.mkdir(parents=True,exist_ok=False);work=d/'work';work.mkdir()
 harness=Path(__file__).read_bytes();(d/'harness.py').write_bytes(harness)
 source_root=ROOT/('bench/agent-rs' if name=='rust' else 'bench/agent-'+name)
 sources={str(p.relative_to(ROOT)):digest(p) for p in source_root.rglob('*') if p.is_file() and not any(x in p.parts for x in ('build','target')) and (p.suffix in ('.go','.rs','.c','.h','.zen','.patch') or p.name in ('go.mod','Cargo.toml','Cargo.lock','Makefile'))}
 token=os.urandom(6).hex();steered='STEERED_'+token;followed='FOLLOWUP_'+token;recovered='RECOVERED_'+token;http_recovered='HTTP_RECOVERED_'+token
 session=d/'session.json';binary=ROOT/BINARIES[name];artifact=digest(binary)
 events={};requests=[]
 def observe(req):
  users=[str(m.get('content','')) for m in req.get('messages',[]) if m.get('role')=='user']
  return {'last_user':users[-1] if users else '', 'steering_in_history':any(steered in u for u in users), 'followup_in_history':any(followed in u for u in users)}
 relay=Relay(d/'requests.jsonl',observe_request=observe,abort_on_disconnect=True,allowed_models=[CONTROL_MODEL])
 env=dict(ENV,MODEL=CONTROL_MODEL,OPENROUTER_URL=relay.url,OPENROUTER_API_KEY='local-benchmark-relay')
 command=[str(binary)]+([] if name=='zen' else ['-m',CONTROL_MODEL])+['-C',str(work),'--session',str(session)]
 p=subprocess.Popen(command,env=env,cwd=ROOT,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,start_new_session=True)
 sel=selectors.DefaultSelector();sel.register(p.stdout,selectors.EVENT_READ,'stdout');sel.register(p.stderr,selectors.EVENT_READ,'stderr')
 streams={'stdout':bytearray(),'stderr':bytearray()};http_output_offset=0;chunks=[];stage='steer';started=time.monotonic();failure=None
 def send(text):
  p.stdin.write(text.encode());p.stdin.flush()
 def marker(word):
  return any(re.search(rb'(?m)^(?:[A-Za-z0-9_-]*>\s*)*'+word.encode()+rb'\r?$',raw) for raw in streams.values())
 try:
  send("Use bash exactly once to run: printf 'ACTIVE_STEER\\n'; sleep 2; printf 'FIRST_DONE\\n'. Then do not call tools again and reply INITIAL_DONE.\n")
  while sel.get_map():
   if time.monotonic()-started>150:raise TimeoutError('interactive acceptance deadline')
   for key,_ in sel.select(.05):
    raw=os.read(key.fileobj.fileno(),65536)
    if not raw:sel.unregister(key.fileobj);continue
    kind=key.data;chunks.append({'stream':kind,'offset':len(streams[kind]),'bytes':len(raw),'monotonic':time.monotonic()});streams[kind].extend(raw)
   now=time.monotonic();stdout=streams['stdout'].decode(errors='replace')
   if stage=='steer' and marker('ACTIVE_STEER'):
    events['steer_sent']=now;send('/steer Do not call more tools. Reply exactly '+steered+'.\n/followup Do not call tools. Reply exactly '+followed+'.\n');stage='followup'
   elif stage=='followup' and followed in stdout:
    events['followup_seen']=now;send("Use bash to run exactly: echo $$ > shell.pid; printf 'CANCEL_READY\\n'; sleep 15; printf BAD > must-not-exist.txt. Then reply LATE_DONE.\n");stage='shell_cancel'
   elif stage=='shell_cancel' and marker('CANCEL_READY'):
    events['shell_cancel_sent']=now;send('/cancel\n/followup Do not use tools. Reply exactly '+recovered+'.\n');stage='shell_recover'
   elif stage=='shell_recover' and recovered in stdout:
    events['shell_recovered']=now;http_output_offset=len(streams['stdout']);send('Do not use tools. Write 500 numbered short sentences about a garden. Start immediately with 1. MODEL_STREAM_START_'+token+'. Then continue to 500 without stopping.\n');stage='http_cancel'
   elif stage=='http_cancel' and ('MODEL_STREAM_START_'+token in stdout or re.search(rb'(?:^|\n)(?:[A-Za-z0-9_-]*>\s*)*1[.)]\s+\S',streams['stdout'][http_output_offset:])):
    events['http_cancel_sent']=now;send('/cancel\n/followup Do not use tools. Reply exactly '+http_recovered+'.\n');stage='http_recover'
   elif stage=='http_recover' and http_recovered in stdout:
    events['http_recovered']=now;send('/quit\n');stage='done'
  p.wait(timeout=5)
 except Exception as e:
  failure=type(e).__name__+': '+str(e)
  try:os.killpg(p.pid,signal.SIGKILL)
  except ProcessLookupError:pass
  p.wait(timeout=5)
 finally:
  sel.close()
  if not p.stdin.closed:p.stdin.close()
  (d/'stdout.txt').write_bytes(streams['stdout']);(d/'stderr.txt').write_bytes(streams['stderr'])
  (d/'chunks.json').write_text(json.dumps(chunks,indent=2)+'\n')
  relay.close()
 # Check the canceled shell's delayed effect after its original deadline.
 if 'shell_cancel_sent' in events:
  remaining=events['shell_cancel_sent']+16-time.monotonic()
  if remaining>0:time.sleep(remaining)
 stdout=streams['stdout'].decode(errors='replace');rows=relay.rows
 recovered_requests=[r for r in rows if recovered in r.get('observation',{}).get('last_user','') and http_recovered not in r.get('observation',{}).get('last_user','')]
 http_requests=[r for r in rows if http_recovered in r.get('observation',{}).get('last_user','')]
 snapshot=json.loads(session.read_text()) if session.exists() else {};pending=set();valid=True
 for m in snapshot.get('messages',[]):
  if m.get('role')=='tool':
   if m.get('tool_call_id') not in pending:valid=False
   pending.discard(m.get('tool_call_id'))
  else:
   if pending:valid=False
   pending.update(t.get('id') for t in m.get('tool_calls',[]))
 checks={
  'exit':p.returncode==0 and failure is None and stage=='done',
  'quit_without_stdin_eof':p.returncode==0 and stage=='done',
  'steering_effect':steered in stdout and followed in stdout and stdout.index(steered)<stdout.index(followed),
  'followup_waits':any(r.get('observation',{}).get('steering_in_history') and not r.get('observation',{}).get('followup_in_history') for r in rows) and any(followed in r.get('observation',{}).get('last_user','') for r in rows),
  'shell_cancel_prompt':bool(recovered_requests) and 'shell_cancel_sent' in events and min(r['started_monotonic'] for r in recovered_requests)-events['shell_cancel_sent']<3,
  'shell_cancel_no_delayed_effect':not (work/'must-not-exist.txt').exists() and 'shell_cancel_sent' in events,
  'after_shell_cancel_usable':recovered in stdout,
  'http_cancel_prompt':bool(http_requests) and 'http_cancel_sent' in events and min(r['started_monotonic'] for r in http_requests)-events['http_cancel_sent']<3,
  'http_request_disconnected':any(r.get('client_disconnected') for r in rows),
  'after_http_cancel_usable':http_recovered in stdout,
  'session_groups_valid':bool(snapshot.get('messages')) and valid and not pending,
  'artifact_unchanged':digest(binary)==artifact,
  'real_provider':bool(rows) and all(r.get('status')==200 and not r.get('relay_error') and not r.get('provider_error') for r in rows),
 }
 result={'agent':name,'checks':checks,'events':events,'failure':failure,'exit':p.returncode,'artifact_sha256':artifact,'harness_sha256':hashlib.sha256(harness).hexdigest(),'source_sha256':sources,'requests':len(rows),'model':CONTROL_MODEL}
 (d/'result.json').write_text(json.dumps(result,indent=2)+'\n');print(json.dumps(result),flush=True)
 return result

def main():
 p=argparse.ArgumentParser(description=__doc__);p.add_argument('--agents',nargs='+',choices=BINARIES,required=True);p.add_argument('--output',type=Path,required=True);a=p.parse_args()
 credentials=ROOT/'.env.openrouter'
 if credentials.exists():
  for line in credentials.read_text().splitlines():
   line=line.removeprefix('export ').strip()
   if line.startswith('OPENROUTER_API_KEY='):os.environ['OPENROUTER_API_KEY']=shlex.split(line.split('=',1)[1])[0]
 if not os.environ.get('OPENROUTER_API_KEY'):raise SystemExit('OPENROUTER_API_KEY required')
 out=a.output.resolve();out.mkdir(parents=True,exist_ok=True);results=[run(n,out) for n in a.agents]
 return 0 if all(all(r['checks'].values()) for r in results) else 1
if __name__=='__main__':raise SystemExit(main())
