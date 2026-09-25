import os, pathlib, subprocess, time, json, hashlib, re, statistics
root=pathlib.Path('/home/ubuntu/agentfleet')
out=pathlib.Path(__file__).resolve().parent
binary=root/'bench/agent-zen/build/agent-zen'
env=dict(os.environ, PATH='/home/ubuntu/.local/go/bin:'+os.environ['PATH'], OPENROUTER_URL='https://openrouter.ai/api/v1/chat/completions', MODEL='stealth/space-bunny-alpha', REASONING_EFFORT='', ZEN_HTTP2='0')
prompt='Implement the Median function in stats.go so that `go test ./...` passes. Read the test file first. Do not modify the tests. Run go test yourself to verify before you finish.'
meta={'model':env['MODEL'],'endpoint':env['OPENROUTER_URL'],'stream':True,'reasoning_effort':'unspecified','prompt':prompt,'agent_sha256':hashlib.sha256(binary.read_bytes()).hexdigest(),'repo_commit':subprocess.check_output(['git','rev-parse','HEAD'],cwd=root,text=True).strip(),'compiler_commit':subprocess.check_output(['git','rev-parse','HEAD'],cwd='/home/ubuntu/zenc',text=True).strip(),'trials':[]}
(out/'results.json').write_text(json.dumps(meta,indent=2)+'\n')
for i in range(1,4):
 d=out/f'trial-{i}'
 subprocess.run([str(root/'bench/seed.sh'),str(d)],check=True)
 started=time.monotonic()
 with (d/'out.log').open('w') as f:
  try:
   r=subprocess.run(['/usr/bin/time','-v','-o',str(d/'resources.txt'),str(binary),'-C',str(d),'--stream',prompt],env=env,stdout=f,stderr=subprocess.STDOUT,timeout=300)
   rc=r.returncode
  except subprocess.TimeoutExpired: rc=124
 elapsed=time.monotonic()-started
 test=subprocess.run(['go','test','-count=1','-v','./...'],cwd=d,env=env,capture_output=True,text=True,timeout=60)
 (d/'verification.txt').write_text(test.stdout+test.stderr)
 unchanged=(d/'stats_test.go').read_bytes()==(root/'bench/task/stats_test.go').read_bytes()
 log=(d/'agent.log').read_text() if (d/'agent.log').exists() else ''
 times=[int(x) for x in re.findall(r'\[model\] turn=\d+ wall=(\d+)ms',log)]
 row={'trial':i,'exit_code':rc,'wall_seconds':round(elapsed,3),'test_exit_code':test.returncode,'tests_unchanged':unchanged,'pass':rc==0 and test.returncode==0 and unchanged,'model_turns':len(times),'model_wall_ms':times,'tool_calls':len(re.findall(r'^· ',log,re.M))}
 meta['trials'].append(row)
 (out/'results.json').write_text(json.dumps(meta,indent=2)+'\n')
 print(json.dumps(row),flush=True)
print('Finished',flush=True)
