#!/usr/bin/env python3
"""Native feature acceptance through real OpenRouter; never synthesizes responses."""
import argparse, copy, fcntl, hashlib, json, os, re, selectors, shlex, signal, stat, subprocess, time
from pathlib import Path
from live import Relay, ROOT, MODEL, ENV

BINARIES = {'go': 'bench/agent-go/build/minagent-go', 'rust': 'bench/agent-rs/target/release/minagent-rs',
            'c': 'bench/agent-c/build/minagent-c', 'zen': 'bench/agent-zen/build/agent-zen'}
BASH_COMMAND = "grep -qx BETA result.txt && printf 'SHELL_OK\\n' > shell.txt && cat result.txt shell.txt"

def digest(p): return hashlib.sha256(p.read_bytes()).hexdigest()

def paired_tools(messages):
    """Check actual call arguments and matched successful results, not just names."""
    pending = {}; successes = set(); valid = True
    for message in messages:
        if message.get('role') == 'tool':
            call = pending.pop(message.get('tool_call_id'), None)
            if call is None:
                valid = False; continue
            name, args = call; result = message.get('content')
            if name == 'read' and args.get('path') == 'seed.txt' and result == 'ALPHA\n': successes.add(name)
            if name == 'write' and args.get('path') == 'result.txt' and args.get('content') == 'ALPHA\n' and result == 'wrote result.txt': successes.add(name)
            if name == 'edit' and args.get('path') == 'result.txt' and args.get('old_string') == 'ALPHA' and args.get('new_string') == 'BETA' and result == 'edited result.txt': successes.add(name)
            if name == 'bash' and args.get('cmd') == BASH_COMMAND and result == 'BETA\nSHELL_OK\n': successes.add(name)
            continue
        if pending: valid = False
        for call in message.get('tool_calls', []):
            cid = call.get('id'); fn = call.get('function', {})
            if message.get('role') != 'assistant' or call.get('type') != 'function' or not isinstance(cid, str) or not cid or cid in pending:
                valid = False; continue
            try: args = json.loads(fn.get('arguments', ''))
            except (ValueError, TypeError): valid = False; continue
            if not isinstance(args, dict): valid = False; continue
            pending[cid] = (fn.get('name'), args)
    return valid and not pending and successes == {'read', 'write', 'edit', 'bash'}

def run_agent(name, output, extended=False, alternate="openai/gpt-4.1-mini"):
    directory = output / name
    directory.mkdir(parents=True, exist_ok=False)
    (directory/'harness.py').write_bytes(Path(__file__).read_bytes())
    parent = directory / 'project'; work = parent / 'work'; work.mkdir(parents=True)
    nonce = 'MEMORY_' + os.urandom(8).hex()
    multiline = ['LINE_' + os.urandom(8).hex(), 'LINE_' + os.urandom(8).hex()]
    markers = ['PARENT_' + os.urandom(8).hex(), 'CHILD_' + os.urandom(8).hex()]
    (parent/'AGENTS.md').write_text('Project marker: '+markers[0]+'. Keep answers concise.\n')
    (work/'AGENTS.md').write_text('Project marker: '+markers[1]+'. Follow the requested file operations.\n')
    (work/'seed.txt').write_text('ALPHA\n')
    skill_token='SKILL_BODY_'+os.urandom(8).hex()
    summary_fact='EARLY_FACT_'+os.urandom(8).hex()
    recent_facts=['RECENT_'+os.urandom(8).hex(),'RECENT_'+os.urandom(8).hex()]
    old_padding=('Legacy scratch note with no new facts. '*40)
    description='SKILL_DESCRIPTION_'+os.urandom(8).hex()
    template_expected='Template arguments: alpha beta | gamma | alpha beta gamma | alpha beta gamma'
    if extended:
        skill_dir=work/'.pi/skills/echo-skill'; skill_dir.mkdir(parents=True)
        (skill_dir/'SKILL.md').write_text('---\nname: echo-skill\ndescription: '+description+'\n---\nDo not use tools. Reply exactly '+skill_token+'.\n')
        manual=work/'.pi/skills/manual-skill';manual.mkdir()
        (manual/'SKILL.md').write_text('---\nname: manual-skill\ndescription: MANUAL_DESCRIPTION_ONLY\ndisable-model-invocation: true\n---\nDo not use tools. Reply exactly MANUAL_LOADED.\n')
        prompts=work/'.pi/prompts';prompts.mkdir()
        (prompts/'argument-check.md').write_text('---\ndescription: Argument expansion fixture\n---\nDo not use tools. Reply exactly: Template arguments: $1 | $2 | $@ | $ARGUMENTS\n')
    current = {'stage': ''}
    def observe(req):
        messages = req.get('messages', [])
        system = '\n'.join(str(m.get('content','')) for m in messages if m.get('role')=='system')
        indices = [system.find(m) for m in markers]
        return {'stage':current['stage'], 'context_present':all(i>=0 for i in indices),
                'context_ordered':0<=indices[0]<indices[1], 'context_absent':all(i<0 for i in indices),
                'remembered_user_message':any(nonce in str(m.get('content','')) for m in messages[:-1] if m.get('role')=='user'),
                'multiline_joined':any('\n'.join(multiline) in str(m.get('content','')) for m in messages if m.get('role')=='user'),
                'has_historical_summary':any('Earlier conversation summary (historical context):' in str(m.get('content','')) for m in messages),
                'old_padding_present':any(old_padding in str(m.get('content','')) for m in messages),
                'summary_request':not req.get('tools') and any('summar' in str(m.get('content','')).lower() for m in messages if m.get('role')=='system'),
                'skill_description':description in system, 'skill_body_in_system':skill_token in system,
                'manual_description_in_system':'MANUAL_DESCRIPTION_ONLY' in system,
                'selected_skill_in_user':bool(messages) and skill_token in str(messages[-1].get('content','')),
                'template_expanded':bool(messages) and template_expected in str(messages[-1].get('content','')),
                'tools': [t.get('function',{}).get('name') for t in req.get('tools',[])]}
    def observe_response(req, raw, row):
        if current['stage']=='live_text':
            filename='live_text-response-'+str(time.monotonic_ns())+'.txt'
            (directory/filename).write_bytes(raw); row['retained_response']=filename
    relay=Relay(directory/'requests.jsonl', observe_request=observe, allowed_models=[MODEL,alternate], observe_response=observe_response)
    env=dict(ENV, MODEL=MODEL, OPENROUTER_URL=relay.url, OPENROUTER_API_KEY='local-benchmark-relay')
    binary=ROOT/BINARIES[name]; artifact=digest(binary); artifact_bytes=binary.stat().st_size
    invocations=[]
    def rows(stage): return [r for r in relay.rows if r.get('observation',{}).get('stage')==stage]
    def invoke(stage, flags, prompt=None, stdin=None, explicit_model=True, working=work):
        current['stage']=stage
        command=[str(binary)] + (['-m',MODEL] if explicit_model and name!='zen' else []) + ['-C',str(working)] + flags + ([] if prompt is None else [prompt])
        started=time.monotonic(); deadline=started+240
        p=subprocess.Popen(command,env=env,cwd=ROOT,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,start_new_session=True)
        timeout=False; sel=selectors.DefaultSelector()
        streams={'stdout':bytearray(),'stderr':bytearray()}; observed={}; chunks=[]
        def kill():
            try: os.killpg(p.pid,signal.SIGKILL)
            except ProcessLookupError: pass
        try:
            # Inputs are short scripts; os.write on nonblocking stdin keeps the
            # deadline effective even if a broken child never consumes input.
            data=(stdin or '').encode(); offset=0
            os.set_blocking(p.stdin.fileno(),False)
            if data: sel.register(p.stdin,selectors.EVENT_WRITE,'stdin')
            else: p.stdin.close()
            sel.register(p.stdout,selectors.EVENT_READ,'stdout'); sel.register(p.stderr,selectors.EVENT_READ,'stderr')
            while sel.get_map():
                now=time.monotonic()
                if now>=deadline and not timeout: timeout=True; kill()
                if now>=deadline+2: break
                for key,_ in sel.select(.1):
                    kind=key.data
                    if kind=='stdin':
                        try: offset+=os.write(key.fileobj.fileno(),data[offset:])
                        except BlockingIOError: continue
                        except BrokenPipeError: offset=len(data)
                        if offset==len(data): sel.unregister(key.fileobj); key.fileobj.close()
                        continue
                    chunk=os.read(key.fileobj.fileno(),65536)
                    if not chunk: sel.unregister(key.fileobj); continue
                    timestamp=time.monotonic()
                    chunks.append({'stream':kind,'offset':len(streams[kind]),'bytes':len(chunk),'monotonic':timestamp})
                    streams[kind].extend(chunk)
                    if chunk.strip(): observed.setdefault(kind+'_first',timestamp)
                    if kind=='stdout' and re.match(rb'\s*(?:[A-Za-z0-9_-]*>\s*)?1[.)]\s+\S',streams[kind]):
                        observed.setdefault('numbered_payload_first',timestamp)
                    if kind in ('stdout','stderr'):
                        # Match shell output lines, allowing a terminal prompt;
                        # command traces containing quoted markers do not count.
                        for match in re.finditer(rb'(?m)^(?:[A-Za-z0-9_-]*>\s*)?(PROGRESS_BEGIN|PROGRESS_END)\r?$',streams[kind]):
                            observed.setdefault(match[1].decode(),timestamp)
            try: p.wait(timeout=max(.01,deadline-time.monotonic()))
            except subprocess.TimeoutExpired:
                timeout=True; kill(); p.wait(timeout=5)
        finally:
            if p.poll() is None: kill(); p.wait(timeout=5)
            sel.close()
            for pipe in (p.stdin,p.stdout,p.stderr):
                if not pipe.closed: pipe.close()
        stdout=bytes(streams['stdout']); stderr=bytes(streams['stderr'])
        (directory/(stage+'.stdout')).write_bytes(stdout); (directory/(stage+'.stderr')).write_bytes(stderr)
        (directory/(stage+'.chunks.json')).write_text(json.dumps(chunks,indent=2)+'\n')
        idle=relay.idle.wait(5)
        row={'stage':stage,'exit':p.returncode,'timeout':timeout,'relay_idle':idle,'seconds':time.monotonic()-started,'observed_monotonic':observed}
        invocations.append(row)
        print(json.dumps({'agent':name,**row}),flush=True)
        if not idle: raise RuntimeError('relay did not finish this stage before the next invocation')
        return p.returncode,stdout.decode(errors='replace')
    checks={}
    session=directory/'session.json'
    try:
        rc,out=invoke('tools',['--stream','--session',str(session)],
          'Remember this non-secret fixture identifier for later: '+nonce+'. Complete exactly these actions using all four tools: '
          'use read to read seed.txt; use write to create result.txt containing ALPHA followed by a newline; '
          'use edit to replace ALPHA with BETA in result.txt; finally use bash with exactly this JSON argument object: '+json.dumps({'cmd':BASH_COMMAND})+'. '
          'Do not substitute bash for read, write, or edit. Then say DONE.')
        saved=json.loads(session.read_text()) if session.exists() else {}
        checks['four_tools']=rc==0 and paired_tools(saved.get('messages',[])) and (work/'result.txt').read_text()=='BETA\n' and (work/'shell.txt').read_text()=='SHELL_OK\n'
        checks['session_format']=type(saved.get('version')) is int and saved['version']==1 and saved.get('cwd')==str(work) and saved.get('model')==MODEL
        checks['session_permissions']=stat.S_IMODE(session.stat().st_mode)==0o600
        checks['ancestor_instructions']=bool(rows('tools')) and all(r['observation']['context_ordered'] for r in rows('tools'))
        original_messages=saved.get('messages',[])
        rc,out=invoke('resume',['--stream','--resume',str(session)],'Without calling tools, reply with only the non-secret fixture identifier I asked you to remember.')
        checks['resume_memory']=rc==0 and nonce in out and any(r['observation']['remembered_user_message'] for r in rows('resume'))
        grown=json.loads(session.read_text())['messages']
        checks['history_grows']=len(grown)>len(original_messages) and grown[:len(original_messages)]==original_messages
        rc,out=invoke('no_context',['--stream','--no-context-files','--session',str(directory/'plain.json')],'Reply only HELLO. Do not use tools.')
        checks['disable_instructions']=rc==0 and bool(rows('no_context')) and all(r['observation']['context_absent'] for r in rows('no_context'))
        exported=directory/'export.json'
        rc,out=invoke('interactive',['--resume',str(session)],stdin='Without tools reply only the non-secret fixture identifier I asked you to remember.\n/model '+alternate+'\nWithout tools reply only the non-secret fixture identifier I asked you to remember.\n/export '+str(exported)+'\n/quit\n')
        checks['interactive_history']=rc==0 and out.count(nonce)==2
        checks['model_switch']=rc==0 and any(r.get('model')==alternate and r['observation']['remembered_user_message'] for r in rows('interactive'))
        checks['export']=exported.exists() and json.loads(exported.read_text())==json.loads(session.read_text()) and stat.S_IMODE(exported.stat().st_mode)==0o600
        rc,out=invoke('resume_export',['--resume',str(exported)],'Without tools, reply only the non-secret fixture identifier I asked you to remember.',explicit_model=False)
        checks['export_resume_model']=rc==0 and nonce in out and bool(rows('resume_export')) and all(r.get('model')==alternate and r['observation']['remembered_user_message'] for r in rows('resume_export')) and json.loads(exported.read_text()).get('model')==alternate
        rc,out=invoke('multiline',[],stdin='Without tools repeat the next two lines exactly:\\\n'+multiline[0]+'\\\n'+multiline[1]+'\n/quit\n')
        checks['multiline_input']=rc==0 and all(word in out for word in multiline) and len(rows('multiline'))==1 and rows('multiline')[0]['observation']['multiline_joined']
        rc,out=invoke('live_text',[],stdin='Do not call tools. Write exactly 120 numbered short sentences describing a garden. Use 1. as the first number. Start immediately with sentence 1. No preamble.\n/quit\n')
        timing=invocations[-1]['observed_monotonic']; text_rows=rows('live_text')
        checks['visible_text_stream']=rc==0 and len(text_rows)==1 and text_rows[0].get('stream') is True and text_rows[0].get('status')==200 and not text_rows[0].get('provider_error') and not text_rows[0].get('relay_error') and text_rows[0]['started_monotonic']<=timing.get('numbered_payload_first',float('inf'))<text_rows[0]['completed_monotonic']-.05
        rc,out=invoke('live_shell',[],stdin="Use bash to run exactly: printf 'PROGRESS_BEGIN\\n'; sleep 3; printf 'PROGRESS_END\\n'. Then reply DONE.\n/quit\n")
        timing=invocations[-1]['observed_monotonic']
        checks['visible_shell_stream']=rc==0 and all(k in timing for k in ('PROGRESS_BEGIN','PROGRESS_END')) and timing['PROGRESS_END']-timing['PROGRESS_BEGIN']>2.5
        # Guard checks use live-created snapshots or deliberately invalid copies;
        # the Python process holds a lock but never supplies model responses.
        def refuses(stage, flags, guarded, **kwargs):
            before=digest(guarded); requests=len(relay.rows)
            rc,_=invoke(stage,flags,'Reply hello.',**kwargs)
            return rc!=0 and not invocations[-1]['timeout'] and digest(guarded)==before and len(relay.rows)==requests
        checks['refuse_existing']=refuses('refuse_existing',['--session',str(session)],session)
        invalid=directory/'invalid.json'; invalid.write_text('{"version":999}')
        checks['refuse_invalid']=refuses('refuse_invalid',['--resume',str(invalid)],invalid)
        malformed=directory/'malformed.json'; malformed.write_text('{"version":1,"messages":[')
        checks['refuse_malformed_json']=refuses('refuse_malformed_json',['--resume',str(malformed)],malformed)
        bad_pair=directory/'bad-pair.json'; pair_doc=copy.deepcopy(saved)
        first_tool=next(i for i,m in enumerate(pair_doc['messages']) if m.get('role')=='tool')
        pair_doc['messages'][first_tool]['tool_call_id']='unpaired-'+os.urandom(8).hex()
        bad_pair.write_text(json.dumps(pair_doc))
        checks['refuse_tool_pair']=refuses('refuse_tool_pair',['--resume',str(bad_pair)],bad_pair)
        checks['refuse_cwd_mismatch']=refuses('refuse_cwd_mismatch',['--resume',str(session)],session,working=parent)
        with Path(str(session)+'.lock').open('r+b') as lock:
            fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
            checks['refuse_concurrent_writer']=refuses('refuse_concurrent_writer',['--resume',str(session)],session)
        if extended:
            checks['skill_catalog_lazy']=bool(rows('tools')) and all(r['observation']['skill_description'] and not r['observation']['skill_body_in_system'] and not r['observation']['manual_description_in_system'] for r in rows('tools'))
            rc,out=invoke('skill_load',['--resume',str(session)],'/skill:echo-skill follow the skill',explicit_model=False)
            checks['skill_on_demand']=rc==0 and skill_token in out and bool(rows('skill_load')) and all(r['observation']['selected_skill_in_user'] and not r['observation']['skill_body_in_system'] for r in rows('skill_load'))
            rc,out=invoke('manual_skill',['--resume',str(session)],'/skill:manual-skill follow the skill',explicit_model=False)
            checks['manual_skill']=rc==0 and 'MANUAL_LOADED' in out
            rc,out=invoke('template',['--resume',str(session)],'/template argument-check "alpha beta" gamma',explicit_model=False)
            checks['template_arguments']=rc==0 and template_expected in out and bool(rows('template')) and all(r['observation']['template_expanded'] for r in rows('template'))
            before=digest(session); count=len(relay.rows)
            rc,_=invoke('missing_skill',['--resume',str(session)],'/skill:does-not-exist',explicit_model=False)
            checks['missing_skill']=rc!=0 and digest(session)==before and len(relay.rows)==count and bool((directory/'missing_skill.stderr').read_text().strip())
            rc,_=invoke('missing_template',['--resume',str(session)],'/template does-not-exist',explicit_model=False)
            checks['missing_template']=rc!=0 and digest(session)==before and len(relay.rows)==count and bool((directory/'missing_template.stderr').read_text().strip())
            branch=directory/'branch.json'; point=len(original_messages)-1
            rc,out=invoke('branch_create',['--resume',str(session)],stdin='/history\n/branch '+str(point)+' '+str(branch)+'\n/quit\n',explicit_model=False)
            branched=json.loads(branch.read_text()) if branch.exists() else {}
            checks['branch_prefix']=rc==0 and branched.get('messages')==original_messages and digest(session)==before and len(relay.rows)==count and stat.S_IMODE(branch.stat().st_mode)==0o600
            checks['history_indices']=bool(re.search(r'(?m)^'+str(point)+r':?\s+assistant\b',(directory/'branch_create.stderr').read_text()))
            branch_before=digest(branch)
            rc,_=invoke('branch_existing',['--resume',str(session)],stdin='/branch '+str(point)+' '+str(branch)+'\n/quit\n',explicit_model=False)
            checks['branch_no_overwrite']=digest(branch)==branch_before and digest(session)==before and len(relay.rows)==count and bool((directory/'branch_existing.stderr').read_text().strip())
            invalid_branch=directory/'invalid-branch.json'
            rc,_=invoke('branch_invalid',['--resume',str(session)],stdin='/branch 1 '+str(invalid_branch)+'\n/quit\n',explicit_model=False)
            checks['branch_reject_user_boundary']=not invalid_branch.exists() and digest(session)==before and len(relay.rows)==count
            rc,out=invoke('branch_continue',['--resume',str(branch)],'Do not use tools. Reply BRANCH_ALTERNATIVE followed by the non-secret fixture identifier from our first task.',explicit_model=False)
            checks['branch_independent_continuation']=rc==0 and 'BRANCH_ALTERNATIVE' in out and nonce in out and digest(session)==before and len(json.loads(branch.read_text())['messages'])>len(original_messages)
            summary_file=directory/'summarized.json'
            rc,out=invoke('summary_seed',['--stream','--session',str(summary_file)],'Remember the exact earlier-conversation fixture identifier '+summary_fact+'. Reply ACK. The following old scratch notes contain no further facts:\n'+old_padding*12)
            checks['summary_seed']=rc==0
            rc,out=invoke('summary_recent',['--resume',str(summary_file)],stdin='Remember '+recent_facts[0]+'. Reply ACK.\nRemember '+recent_facts[1]+'. Reply ACK.\n/quit\n')
            original_summary=json.loads(summary_file.read_text())
            rc,out=invoke('compact',['--resume',str(summary_file)],stdin='/compact\n/quit\n')
            summarized=json.loads(summary_file.read_text());cut=summarized.get('summary_through',0)
            checks['semantic_summary']=rc==0 and bool(summarized.get('summary','').strip()) and summary_fact in summarized.get('summary','') and bool(rows('compact')) and all(r['observation']['summary_request'] and r.get('stream') is not True for r in rows('compact'))
            user_indices=[i for i,m in enumerate(original_summary['messages']) if m['role']=='user']
            expected_cut=user_indices[-2]
            checks['summary_preserves_history']=summarized['messages']==original_summary['messages'] and cut==expected_cut and sum(m['role']=='user' for m in summarized['messages'][cut:])==2
            rc,out=invoke('summary_resume',['--stream','--resume',str(summary_file)],'Without tools, reply with the earlier user-provided identifier beginning EARLY_FACT_ and both recent remembered identifiers beginning RECENT_. Do not return project markers from AGENTS.md. No other text.')
            checks['summary_resume_recall']=rc==0 and all(f in out for f in [summary_fact,*recent_facts]) and bool(rows('summary_resume')) and all(r['observation']['has_historical_summary'] and not r['observation']['old_padding_present'] for r in rows('summary_resume'))
            malformed_summary=directory/'invalid-summary.json';bad=json.loads(summary_file.read_text());bad['summary_through']=1;malformed_summary.write_text(json.dumps(bad))
            checks['summary_invalid_metadata']=refuses('summary_invalid_metadata',['--resume',str(malformed_summary)],malformed_summary)
            for label,fields in [('missing_summary_pair',{'summary':''}),('null_summary',{'summary':None,'summary_through':None})]:
                bad=json.loads(summary_file.read_text());bad.pop('summary',None);bad.pop('summary_through',None);bad.update(fields)
                invalid=directory/(label+'.json');invalid.write_text(json.dumps(bad))
                checks[label]=refuses(label,['--resume',str(invalid)],invalid)
            summary_branch=directory/'summary-branch.json';summary_before=digest(summary_file)
            rc,_=invoke('summary_branch',['--resume',str(summary_file)],stdin='/branch '+str(expected_cut-1)+' '+str(summary_branch)+'\n/quit\n',explicit_model=False)
            branch_doc=json.loads(summary_branch.read_text()) if summary_branch.exists() else {}
            checks['summary_branch_reset']=rc==0 and not branch_doc.get('summary') and not branch_doc.get('summary_through') and branch_doc.get('messages')==original_summary['messages'][:expected_cut] and digest(summary_file)==summary_before
    except Exception as e:
        checks['harness_completed']=False
        (directory/'failure.txt').write_text(type(e).__name__+': '+str(e)+'\n')
    finally: relay.close()
    checks['unchanged_artifact']=digest(binary)==artifact
    checks['real_provider_success']=bool(relay.rows) and all(r.get('status')==200 and not r.get('provider_error') and not r.get('relay_error') for r in relay.rows)
    checks['no_timeouts']=all(not r['timeout'] for r in invocations)
    result={'agent':name,'model':MODEL,'artifact_sha256':artifact,'artifact_bytes':artifact_bytes,'checks':checks,'invocations':invocations,
            'requests':len(relay.rows),'cost':sum(r.get('usage',{}).get('cost',0) or 0 for r in relay.rows),
            'harness_sha256':digest(Path(__file__)),
            'source_sha256':{str(p.relative_to(ROOT)):digest(p) for p in (ROOT/('bench/agent-rs' if name=='rust' else 'bench/agent-'+name)).rglob('*') if p.is_file() and p.suffix in ('.go','.c','.h','.rs','.zen') and not any(x in p.parts for x in ('build','target'))},
            'extended':extended,
            'scope':'Native feature acceptance, not complete Pi parity or a runtime ranking.'}
    (directory/'result.json').write_text(json.dumps(result,indent=2)+'\n')
    return result

def main():
    global MODEL
    p=argparse.ArgumentParser(description=__doc__); p.add_argument('--agents',nargs='+',choices=list(BINARIES),required=True); p.add_argument('--output',type=Path,required=True)
    p.add_argument('--extended',action='store_true',help='Also check native branches, templates, skills and semantic summaries')
    p.add_argument('--model',default=MODEL)
    p.add_argument('--alternate-model',default='openai/gpt-4.1-mini')
    args=p.parse_args()
    MODEL=args.model
    if MODEL==args.alternate_model:raise SystemExit('Model-switch acceptance requires two distinct model IDs')
    # Local credentials override stale inherited credentials; values are never logged.
    credentials=ROOT/'.env.openrouter'
    if credentials.exists():
        for line in credentials.read_text().splitlines():
            line=line.removeprefix('export ').strip()
            if line.startswith('OPENROUTER_API_KEY='):
                os.environ['OPENROUTER_API_KEY']=shlex.split(line.split('=',1)[1])[0]
    if not os.environ.get('OPENROUTER_API_KEY'): raise SystemExit('OPENROUTER_API_KEY required')
    output=args.output.resolve(); output.mkdir(parents=True,exist_ok=True)
    results=[run_agent(name,output,args.extended,args.alternate_model) for name in args.agents]
    # Separate --agents invocations can share a campaign output directory.
    aggregate=[json.loads(path.read_text()) for path in sorted(output.glob('*/result.json'))]
    (output/'summary.json').write_text(json.dumps(aggregate,indent=2)+'\n')
    return 0 if all(all(r['checks'].values()) for r in results) else 1
if __name__=='__main__': raise SystemExit(main())
