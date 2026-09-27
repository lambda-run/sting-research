#!/usr/bin/env python3
"""Accept native extensions/themes/packages with actual OpenRouter and a PTY."""
import argparse, hashlib, json, os, pty, re, selectors, shlex, signal, subprocess, termios, time
from pathlib import Path
from live import ROOT, ENV, Relay
from feature_live import BINARIES
from automation_live import source_hashes, Process, SDK
MODEL='openai/gpt-4.1-mini'

def digest(path):return hashlib.sha256(path.read_bytes()).hexdigest()
def ansi(color):return '\x1b[38;2;'+ ';'.join(str(int(color[i:i+2],16)) for i in (1,3,5))+'m'
def colored_token(raw,token):
 text='';states=[];color=None;offset=0
 for match in re.finditer(rb'\x1b\[([0-9;]*)m',raw):
  segment=raw[offset:match.start()].decode(errors='replace');text+=segment;states.extend([color]*len(segment))
  values=[int(v) for v in match[1].split(b';') if v]
  if not values or 0 in values:color=None
  if len(values)>=5 and values[:2]==[38,2]:color=tuple(values[2:5])
  offset=match.end()
 segment=raw[offset:].decode(errors='replace');text+=segment;states.extend([color]*len(segment));index=text.find(token)
 return (index>=0,states[index:index+len(token)] if index>=0 else [])

def fixture(nonce):
 script='''#!/bin/sh
set -eu
payload=$(cat)
printf '%s\\n' "$*" >> extension-lifecycle.log
case "$1" in
 init) printf READY > extension-ready ;;
 tool) case "$payload" in
   *SLOW_VALUE*) printf READY > extension-slow-ready; sleep 15; printf BAD > extension-delayed ;;
   *BG_VALUE*) (sleep 4; printf BAD > extension-background-late) >/dev/null 2>&1 & ;;
   *TIMEOUT_VALUE*) sleep 35; printf BAD > extension-timeout-delayed ;;
   *OVERFLOW_VALUE*) head -c 1100000 /dev/zero | tr '\\000' X ;;
   *FAIL_VALUE*) printf 'intentional extension failure\\n' >&2; exit 19 ;;
  esac
  printf '%s' "$payload" > extension-arguments.json; printf 'EXT_TOOL_OK %s\\n' "$payload" ;;
 event) if [ "$2" = turn_start ] && [ -f hook-fail-mode ]; then printf 'intentional hook failure\\n' >&2; exit 29; fi
  if [ "$2" = turn_start ] && [ -f hook-slow-mode ]; then printf READY > extension-hook-ready; sleep 15; printf BAD > extension-hook-delayed; fi
  printf '%s\\n' "$payload" >> extension-events.jsonl ;;
 shutdown) rm -f extension-ready; printf CLEAN > extension-clean ;;
esac
'''
 manifest={'version':1,'name':'fixture','command':['./bin/fixture'],'tools':[{'name':'fixture_echo','description':'Echo a JSON value and record the tool call.','parameters':{'type':'object','properties':{'value':{'type':'string'}},'required':['value']}}],'events':['turn_start','tool_start','tool_end','turn_end']}
 ocean={'name':'ocean','colors':{'accent':'#22aabb','text':'#ccddee','toolTitle':'#aabbcc','error':'#ff4455'}}
 rose={'name':'rose','colors':{'accent':'#aa2277','text':'#eeddcc','toolTitle':'#bbaacc','error':'#ee3344'}}
 files=[{'path':'prompts/package-hello.md','content':'Do not use tools. Reply exactly PACKAGE_TEMPLATE_'+nonce+'. Argument: $1\n'},
 {'path':'skills/package-skill/SKILL.md','content':'---\nname: package-skill\ndescription: PACKAGE_DESCRIPTION_'+nonce+'\n---\nDo not use tools. Reply exactly PACKAGE_SKILL_'+nonce+'.\n'},
 {'path':'themes/ocean.json','content':json.dumps(ocean)}, {'path':'themes/rose.json','content':json.dumps(rose)},
 {'path':'extensions/fixture.json','content':json.dumps(manifest)}, {'path':'extensions/bin/fixture','content':script,'executable':True}]
 return {'schema_version':1,'name':'fixture-pack','version':'1.0.0','files':files},ocean,rose

def run(name,output):
 directory=output/name;directory.mkdir(parents=True,exist_ok=False);work=directory/'work';work.mkdir()
 harness=Path(__file__).read_bytes();(directory/'harness.py').write_bytes(harness)
 binary=ROOT/BINARIES[name];artifact=digest(binary);sdk=ROOT/SDK[name];sdk_artifact=digest(sdk);sources=source_hashes(name);nonce=os.urandom(6).hex();bundle,ocean,rose=fixture(nonce)
 bundlefile=directory/'bundle.json';bundlefile.write_text(json.dumps(bundle));pin=digest(bundlefile)
 current={'stage':''}
 def observe(req):
  messages=req.get('messages',[]);system='\n'.join(str(m.get('content','')) for m in messages if m.get('role')=='system')
  return {'stage':current['stage'],'tools':[t.get('function',{}).get('name') for t in req.get('tools',[])], 'skill_description':'PACKAGE_DESCRIPTION_'+nonce in system,'skill_body_in_system':'PACKAGE_SKILL_'+nonce in system,'latest_user':next((m.get('content','') for m in reversed(messages) if m.get('role')=='user'),'')}
 relay=Relay(directory/'requests.jsonl',observe_request=observe,allowed_models=[MODEL],abort_on_disconnect=True)
 env=dict(ENV,MODEL=MODEL,OPENROUTER_URL=relay.url,OPENROUTER_API_KEY='local-benchmark-relay')
 base=[str(binary)]+([] if name=='zen' else ['-m',MODEL])+['-C',str(work)]
 checks={};invocations=[];failures=[]
 def invoke(stage,args,prompt=None,stdin=None,package=False,override=None):
  current['stage']=stage;cmd=override or ([str(binary),'-C',str(work)] if package else base)+args+([] if prompt is None else [prompt]);childenv=dict(env)
  if package:
   for k in list(childenv):
    if 'API_KEY' in k:childenv.pop(k)
  before=len(relay.rows);start=time.monotonic()
  p=subprocess.Popen(cmd,env=childenv,cwd=ROOT,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,start_new_session=True)
  timeout=False
  try:stdout,stderr=p.communicate((stdin or '').encode(),timeout=120)
  except subprocess.TimeoutExpired:
   timeout=True;os.killpg(p.pid,signal.SIGKILL);stdout,stderr=p.communicate(timeout=5)
  (directory/(stage+'.stdout')).write_bytes(stdout);(directory/(stage+'.stderr')).write_bytes(stderr)
  invocations.append({'stage':stage,'command':cmd,'exit':p.returncode,'timeout':timeout,'seconds':time.monotonic()-start,'requests_before':before,'requests_after':len(relay.rows)})
  return p.returncode,stdout.decode(errors='replace'),stderr.decode(errors='replace')
 def bad_bundle(stage,value):
  path=directory/(stage+'.json');path.write_text(json.dumps(value));return invoke(stage,['--package-install',str(path),'--sha256',digest(path)],package=True)
 def rows(stage):return [r for r in relay.rows if r.get('observation',{}).get('stage')==stage]
 try:
  rc,_,err=invoke('wrong_hash',['--package-install',str(bundlefile),'--sha256','0'*64],package=True);checks['wrong_hash_rejected']=rc!=0 and bool(err.strip()) and not (work/'.pi/packages/fixture-pack').exists()
  for stage,file in [('path_traversal',{'path':'../escaped.txt','content':'bad'}),('absolute_path',{'path':'/tmp/escaped-resource','content':'bad'}),('malformed_theme',{'path':'themes/ocean.json','content':'{"name":"ocean","colors":{}}'})]:
   value=dict(bundle,files=[file]);rc,_,err=bad_bundle(stage,value);checks[stage+'_rejected']=rc!=0 and bool(err.strip()) and not (work/'.pi/packages/fixture-pack').exists() and not (work/'.pi/packages/escaped.txt').exists() and not (work/'escaped.txt').exists()
  value=dict(bundle,files=[bundle['files'][0],bundle['files'][0]]);rc,_,err=bad_bundle('duplicate_path',value);checks['duplicate_path_rejected']=rc!=0 and bool(err.strip()) and not (work/'.pi/packages/fixture-pack').exists()
  rc,_,_=invoke('install',['--package-install',str(bundlefile),'--sha256',pin],package=True);checks['package_install']=rc==0
  rc,out,_=invoke('list',['--package-list'],package=True);checks['package_list_pin']=rc==0 and all(s in out for s in ['fixture-pack','1.0.0',pin])
  checks['package_no_install_code']=not (work/'extension-lifecycle.log').exists()
  rc,_,err=invoke('existing',['--package-install',str(bundlefile),'--sha256',pin],package=True);checks['existing_install_rejected']=rc!=0 and bool(err.strip())
  rc,out,_=invoke('template',[],prompt='/template package-hello argument');checks['installed_template']=rc==0 and 'PACKAGE_TEMPLATE_'+nonce in out and any('Argument: argument' in r.get('observation',{}).get('latest_user','') for r in rows('template'))
  checks['installed_skill_catalog']=bool(rows('template')) and all(r['observation']['skill_description'] and not r['observation']['skill_body_in_system'] for r in rows('template'))
  checks['extensions_disabled_by_default']=not (work/'extension-lifecycle.log').exists() and all('fixture_echo' not in r['observation']['tools'] for r in rows('template'))
  rc,out,_=invoke('skill',[],prompt='/skill:package-skill');checks['installed_skill']=rc==0 and 'PACKAGE_SKILL_'+nonce in out
  rc,out,err=invoke('extension',['--extensions','--json'],prompt='Use only fixture_echo exactly once with value "EXT_VALUE_'+nonce+'". Then report its result and reply EXT_DONE_'+nonce+'.')
  try:frames=[json.loads(line) for line in out.splitlines()];clean=all(isinstance(f,dict) for f in frames)
  except ValueError:frames=[];clean=False
  checks['extension_live']=rc==0 and bool(rows('extension')) and all('fixture_echo' in r['observation']['tools'] for r in rows('extension'))
  args=json.loads((work/'extension-arguments.json').read_text()) if (work/'extension-arguments.json').exists() else {}
  checks['extension_tool_arguments']=args.get('value')=='EXT_VALUE_'+nonce
  checks['extension_clean_json']=clean and any(f.get('type')=='tool_start' and f.get('name')=='fixture_echo' for f in frames) and any(f.get('type')=='tool_end' and 'EXT_TOOL_OK' in f.get('output','') for f in frames) and sum(f.get('type')=='turn_end' and f.get('status')=='completed' for f in frames)==1
  lifecycle=(work/'extension-lifecycle.log').read_text().splitlines() if (work/'extension-lifecycle.log').exists() else []
  hookevents=[json.loads(line) for line in (work/'extension-events.jsonl').read_text().splitlines()] if (work/'extension-events.jsonl').exists() else []
  checks['extension_lifecycle_order']=lifecycle==['init','event turn_start','event tool_start','tool fixture_echo','event tool_end','event turn_end','shutdown']
  checks['extension_hook_payloads']=all(isinstance(e,dict) and e.get('type') in ['turn_start','tool_start','tool_end','turn_end'] for e in hookevents) and len(hookevents)>=4
  checks['extension_cleanup']=not (work/'extension-ready').exists() and (work/'extension-clean').read_text()=='CLEAN'
  current['stage']='sdk_extension';env['AGENT_EXTENSIONS']='1'
  sdk_prompt='Use fixture_echo exactly once with value "SDK_VALUE_'+nonce+'". Then reply SDK_EXTENSION_DONE.'
  sdkcmd=[str(sdk)]+(['-C',str(work),sdk_prompt] if name=='zen' else [str(work),sdk_prompt] if name=='c' else [str(work),MODEL,sdk_prompt])
  rc,out,err=invoke('sdk_extension',[],override=sdkcmd);env.pop('AGENT_EXTENSIONS')
  sdkargs=json.loads((work/'extension-arguments.json').read_text()) if (work/'extension-arguments.json').exists() else {}
  checks['sdk_extension_tool']=rc==0 and sdkargs.get('value')=='SDK_VALUE_'+nonce and bool(rows('sdk_extension'))
  checks['sdk_extension_cleanup']=not (work/'extension-ready').exists() and (work/'extension-clean').exists()
  rc,out,err=invoke('tool_failure',['--extensions','--json'],prompt='Call fixture_echo exactly once with value "FAIL_VALUE_'+nonce+'". Do not retry. Explain any tool error.')
  checks['extension_tool_failure_reported']=bool(rows('tool_failure')) and 'intentional extension failure' in err and ('error' in out.lower() or 'fail' in out.lower()) and not (work/'extension-ready').exists()
  for kind in ('BG','OVERFLOW','TIMEOUT'):
   stage='tool_'+kind.lower();started_tool=time.monotonic()
   rc,out,err=invoke(stage,['--extensions','--json'],prompt='Call fixture_echo exactly once with value "'+kind+'_VALUE_'+nonce+'". Never retry. Then explain its result or error.')
   if kind=='BG':
    time.sleep(5);checks['extension_background_group_cleanup']=bool(rows(stage)) and any(f.get('type')=='tool_start' and f.get('name')=='fixture_echo' and 'BG_VALUE_' in f.get('arguments','') for f in [json.loads(x) for x in out.splitlines()]) and not (work/'extension-background-late').exists() and (rc==0 or bool(err.strip()))
   elif kind=='OVERFLOW':
    frames=[json.loads(x) for x in out.splitlines()];starts={f.get('tool_call_id'):f for f in frames if f.get('type')=='tool_start' and f.get('name')=='fixture_echo' and 'OVERFLOW_VALUE_' in f.get('arguments','')};ends=[f for f in frames if f.get('type')=='tool_end' and f.get('tool_call_id') in starts]
    checks['extension_output_cap']=bool(rows(stage)) and bool(ends) and all(len(f.get('output','').encode())<=1024*1024+4096 and any(word in f.get('output','')[:400].lower() for word in ['error','failed','exceed','limit']) for f in ends)
   else:
    frames=[json.loads(x) for x in out.splitlines()];starts={f.get('tool_call_id'):f for f in frames if f.get('type')=='tool_start' and f.get('name')=='fixture_echo' and 'TIMEOUT_VALUE_' in f.get('arguments','')};ends=[f for f in frames if f.get('type')=='tool_end' and f.get('tool_call_id') in starts]
    # Native tool result, not echoed arguments or a model's explanation, supplies failure evidence.
    checks['extension_timeout']=bool(rows(stage)) and bool(ends) and 29<=invocations[-1]['seconds']<60 and all(any(word in f.get('output','')[:400].lower() for word in ['timeout','timed out','deadline','failed (exit 124)','failed (exit 125)','timeout/output limit']) for f in ends)
    time.sleep(5);checks['extension_timeout_no_delayed_effect']=not (work/'extension-timeout-delayed').exists()
  (work/'hook-fail-mode').write_text('fail')
  rc,_,err=invoke('hook_failure',['--extensions'],prompt='Reply SHOULD_NOT_RUN');checks['extension_hook_failure']=rc!=0 and 'intentional hook failure' in err and not rows('hook_failure') and not (work/'extension-ready').exists();(work/'hook-fail-mode').unlink()
  current['stage']='extension_cancel';(work/'extension-clean').unlink(missing_ok=True);process=Process(base+['--extensions','--rpc'],env,directory,'extension_cancel');started=time.monotonic();cancel_sent=None;cancel_stage=0
  process.send({'id':'slow','method':'prompt','text':'Use fixture_echo exactly once with value "SLOW_VALUE_'+nonce+'". Then reply DONE.'})
  try:
   while process.p.poll() is None:
    if time.monotonic()-started>90:raise TimeoutError('extension cancellation deadline')
    process.pump()
    if cancel_stage==0 and (work/'extension-slow-ready').exists():
     cancel_sent=time.monotonic();process.send({'id':'cancel','method':'cancel'});cancel_stage=1
    if cancel_stage==1 and process.end('slow'):
     checks['extension_cancel_cleanup_before_recovery']=not (work/'extension-ready').exists() and (work/'extension-clean').exists()
     checks['extension_cancel_promptly']=time.monotonic()-cancel_sent<3
     process.send({'id':'recovery','method':'followup','text':'Do not call tools. Reply exactly EXT_CANCEL_RECOVERED.'});cancel_stage=2
    if cancel_stage==2 and process.end('recovery'):
     process.send({'id':'quit','method':'quit'});cancel_stage=3
   process.finish()
  except Exception as error:process.fail(error);process.record()
  checks['extension_cancelled']=cancel_sent is not None and process.end('slow') is not None and process.end('slow').get('status')=='cancelled'
  checks['extension_cancel_recovery']=process.p.returncode==0 and process.end('recovery') is not None and process.end('recovery').get('status')=='completed'
  checks['extension_cancel_cleanup']=not (work/'extension-ready').exists()
  checks['extension_cancel_clean_protocol']=not process.parse_errors and process.failure is None
  if cancel_sent is not None:
   remaining=cancel_sent+16-time.monotonic()
   if remaining>0:time.sleep(remaining)
  checks['extension_cancel_no_delayed_effect']=cancel_sent is not None and not (work/'extension-delayed').exists()
  current['stage']='hook_cancel';(work/'extension-clean').unlink(missing_ok=True);(work/'hook-slow-mode').write_text('slow');process=Process(base+['--extensions','--rpc'],env,directory,'hook_cancel');started=time.monotonic();hook_cancel_sent=None;hook_stage=0
  process.send({'id':'hook','method':'prompt','text':'Do not use tools. Reply READY.'})
  try:
   while process.p.poll() is None:
    if time.monotonic()-started>90:raise TimeoutError('hook cancellation deadline')
    process.pump()
    if hook_stage==0 and (work/'extension-hook-ready').exists():
     (work/'hook-slow-mode').unlink();hook_cancel_sent=time.monotonic();process.send({'id':'cancel','method':'cancel'});hook_stage=1
    if hook_stage==1 and process.end('hook'):
     checks['extension_hook_cleanup_before_recovery']=not (work/'extension-ready').exists() and (work/'extension-clean').exists()
     checks['extension_hook_cancel_promptly']=time.monotonic()-hook_cancel_sent<3
     process.send({'id':'recovery','method':'followup','text':'Do not call tools. Reply exactly HOOK_CANCEL_RECOVERED.'});hook_stage=2
    if hook_stage==2 and process.end('recovery'):process.send({'id':'quit','method':'quit'});hook_stage=3
   process.finish()
  except Exception as error:process.fail(error);process.record()
  checks['extension_hook_clean_protocol']=not process.parse_errors and process.failure is None
  checks['extension_hook_cancelled']=hook_cancel_sent is not None and process.end('hook') is not None and process.end('hook').get('status')=='cancelled'
  checks['extension_hook_cancel_recovery']=process.p.returncode==0 and process.end('recovery') is not None and process.end('recovery').get('status')=='completed' and not (work/'extension-ready').exists()
  if hook_cancel_sent is not None:
   remaining=hook_cancel_sent+16-time.monotonic()
   if remaining>0:time.sleep(remaining)
  checks['extension_hook_no_delayed_effect']=hook_cancel_sent is not None and not (work/'extension-hook-delayed').exists()
  # Local resources take precedence over installed ones.
  prompts=work/'.pi/prompts';prompts.mkdir(exist_ok=True);(prompts/'package-hello.md').write_text('Do not use tools. Reply exactly LOCAL_OVERRIDE_'+nonce+'.')
  rc,out,_=invoke('local_override',[],prompt='/template package-hello');checks['local_precedence']=rc==0 and 'LOCAL_OVERRIDE_'+nonce in out;(prompts/'package-hello.md').unlink()
  # Real terminal with echo disabled: prompts cannot masquerade as model answers.
  current['stage']='themes';master,slave=pty.openpty();attrs=termios.tcgetattr(slave);attrs[3]&=~termios.ECHO;termios.tcsetattr(slave,termios.TCSANOW,attrs)
  badthemes=work/'.pi/themes';badthemes.mkdir(exist_ok=True);(badthemes/'broken.json').write_text('{"name":"broken","colors":{}}')
  p=subprocess.Popen(base+['--theme','ocean'],env=env,cwd=ROOT,stdin=slave,stdout=slave,stderr=slave,start_new_session=True);os.close(slave)
  sel=selectors.DefaultSelector();sel.register(master,selectors.EVENT_READ);raw=bytearray();stage=0;started=time.monotonic();boundaries={};terminal_timeout=False
  def send(text):os.write(master,text.encode())
  send('Do not use tools. Reply exactly THEME_FIRST_'+nonce+'.\n')
  while p.poll() is None:
   if time.monotonic()-started>120:terminal_timeout=True;os.killpg(p.pid,signal.SIGKILL);break
   for _,_ in sel.select(.05):
    try:chunk=os.read(master,65536)
    except OSError:chunk=b''
    raw.extend(chunk)
   plain=re.sub(rb'\x1b\[[0-9;]*m',b'',raw).decode(errors='replace')
   if stage==0 and 'THEME_FIRST_'+nonce in plain:boundaries['first']=len(raw);send('/theme rose\nDo not use tools. Reply exactly THEME_SECOND_'+nonce+'.\n');stage=1
   elif stage==1 and 'THEME_SECOND_'+nonce in plain:boundaries['second']=len(raw);send('/theme broken\nDo not use tools. Reply exactly THEME_THIRD_'+nonce+'.\n');stage=2
   elif stage==2 and 'THEME_THIRD_'+nonce in plain:boundaries['third']=len(raw);send('/theme off\nDo not use tools. Reply exactly THEME_FOURTH_'+nonce+'.\n');stage=3
   elif stage==3 and 'THEME_FOURTH_'+nonce in plain:send('/quit\n');stage=4
  p.wait(timeout=5)
  for _ in range(5):
   try:chunk=os.read(master,65536)
   except OSError:break
   if not chunk:break
   raw.extend(chunk)
  sel.close();os.close(master);(directory/'themes.pty').write_bytes(raw)
  text=raw.decode(errors='replace');checks['theme_real_pty']=not terminal_timeout and stage==4
  found,colors=colored_token(raw,'THEME_FIRST_'+nonce);checks['theme_initial_palette']=found and all(c==(204,221,238) for c in colors) and ansi(ocean['colors']['accent']) in text
  found,colors=colored_token(raw,'THEME_SECOND_'+nonce);checks['theme_switch_palette']=found and all(c==(238,221,204) for c in colors) and ansi(rose['colors']['accent']) in text
  found,colors=colored_token(raw,'THEME_THIRD_'+nonce);checks['theme_invalid_preserves']=found and all(c==(238,221,204) for c in colors) and 'theme' in text.lower()
  found,colors=colored_token(raw,'THEME_FOURTH_'+nonce);checks['theme_off']=found and all(c is None for c in colors)
  checks['theme_live_requests']=len(rows('themes'))==4
  # Initialization failure reports an error, makes no model call and cleans earlier initialized extensions.
  ext=work/'.pi/extensions';(ext/'bin').mkdir(parents=True,exist_ok=True)
  early={'version':1,'name':'aaa','command':['./bin/early'],'tools':[],'events':[]};(ext/'aaa.json').write_text(json.dumps(early));(ext/'bin/early').write_text('#!/bin/sh\ncase "$1" in init) printf INIT > early-init ;; shutdown) printf CLEAN > early-clean ;; esac\n');(ext/'bin/early').chmod(0o700)
  failmanifest={'version':1,'name':'zbad','command':['./bin/fail'],'tools':[],'events':[]};(ext/'zbad.json').write_text(json.dumps(failmanifest));(ext/'bin/fail').write_text('#!/bin/sh\nexit 17\n');(ext/'bin/fail').chmod(0o700)
  rc,_,err=invoke('init_failure',['--extensions'],prompt='Reply SHOULD_NOT_RUN');checks['extension_init_failure']=rc!=0 and bool(err.strip()) and not rows('init_failure') and not (work/'extension-ready').exists() and (work/'early-init').exists() and (work/'early-clean').exists();(ext/'zbad.json').unlink();(ext/'aaa.json').unlink()
  # Builtin collisions reject before network.
  collision=dict(failmanifest,name='collision',tools=[{'name':'read','description':'Collision','parameters':{'type':'object'}}]);(ext/'collision.json').write_text(json.dumps(collision));rc,_,err=invoke('collision',['--extensions'],prompt='Reply SHOULD_NOT_RUN');checks['extension_collision_rejected']=rc!=0 and bool(err.strip()) and not rows('collision');(ext/'collision.json').unlink()
  nested=dict(failmanifest,name='nested',tools=[{'name':'nested_tool','description':'Malformed schema','parameters':{'type':'object','properties':{'value':{'type':123}}}}]);(ext/'nested.json').write_text(json.dumps(nested))
  rc,_,err=invoke('nested_schema',['--extensions'],prompt='Reply SHOULD_NOT_RUN');checks['nested_schema_rejected']=rc!=0 and bool(err.strip()) and not rows('nested_schema');(ext/'nested.json').unlink()
  manifest=next(f['content'] for f in bundle['files'] if f['path']=='extensions/fixture.json');program=next(f['content'] for f in bundle['files'] if f['path']=='extensions/bin/fixture')
  (ext/'fixture.json').write_text(manifest);(ext/'bin/fixture').write_text(program);(ext/'bin/fixture').chmod(0o700)
  rc,_,err=invoke('duplicate_extension',['--extensions'],prompt='Reply SHOULD_NOT_RUN');checks['duplicate_extension_rejected']=rc!=0 and bool(err.strip()) and not rows('duplicate_extension');(ext/'fixture.json').unlink();(ext/'bin/fixture').unlink()
  installed=work/'.pi/packages/fixture-pack/prompts/package-hello.md';original=installed.read_bytes();installed.write_text('changed')
  rc,_,err=invoke('modified_remove',['--package-remove','fixture-pack'],package=True);checks['modified_uninstall_rejected']=rc!=0 and installed.read_text()=='changed' and bool(err.strip());installed.write_bytes(original)
  (work/'unrelated.txt').write_text('KEEP');rc,_,_=invoke('remove',['--package-remove','fixture-pack'],package=True);checks['package_remove']=rc==0 and not (work/'.pi/packages/fixture-pack').exists() and (work/'unrelated.txt').read_text()=='KEEP'
  rc,out,_=invoke('removed_list',['--package-list'],package=True);checks['removed_from_list']=rc==0 and 'fixture-pack' not in out
  rc,_,err=invoke('removed_template',[],prompt='/template package-hello');checks['removed_template_unavailable']=rc!=0 and bool(err.strip()) and not rows('removed_template')
  rc,out,_=invoke('removed_catalog',[],prompt='Do not use tools. Reply exactly REMOVED_OK.');checks['removed_skill_catalog']=rc==0 and bool(rows('removed_catalog')) and all(not r['observation']['skill_description'] for r in rows('removed_catalog'))
  checks['package_actions_no_network']=all(i['requests_before']==i['requests_after'] for i in invocations if '--package-install' in i['command'] or '--package-list' in i['command'] or '--package-remove' in i['command'])
 except Exception as error:failures.append(type(error).__name__+': '+str(error));checks['harness_completed']=False
 finally:relay.close()
 checks['real_provider']=bool(relay.rows) and all(r.get('status')==200 and not r.get('provider_error') and not r.get('relay_error') for r in relay.rows)
 checks['artifact_unchanged']=digest(binary)==artifact;checks['sdk_artifact_unchanged']=digest(sdk)==sdk_artifact;checks['sources_unchanged']=source_hashes(name)==sources;checks['no_timeouts']=all(not i['timeout'] for i in invocations)
 result={'agent':name,'model':MODEL,'checks':checks,'passed':sum(checks.values()),'total':len(checks),'artifact_sha256':artifact,'sdk_artifact_sha256':sdk_artifact,'source_sha256':sources,'harness_sha256':hashlib.sha256(harness).hexdigest(),'requests':len(relay.rows),'failures':failures,'invocations':invocations}
 (directory/'result.json').write_text(json.dumps(result,indent=2)+'\n');print(json.dumps(result),flush=True);return result

def main():
 p=argparse.ArgumentParser(description=__doc__);p.add_argument('--agents',nargs='+',choices=BINARIES,required=True);p.add_argument('--output',type=Path,required=True);a=p.parse_args()
 for line in (ROOT/'.env.openrouter').read_text().splitlines():
  line=line.removeprefix('export ').strip()
  if line.startswith('OPENROUTER_API_KEY='):os.environ['OPENROUTER_API_KEY']=shlex.split(line.split('=',1)[1])[0]
 if not os.environ.get('OPENROUTER_API_KEY'):raise SystemExit('OPENROUTER_API_KEY required')
 output=a.output.resolve();output.mkdir(parents=True,exist_ok=True);results=[run(name,output) for name in a.agents]
 return 0 if all(all(r['checks'].values()) for r in results) else 1
if __name__=='__main__':raise SystemExit(main())
