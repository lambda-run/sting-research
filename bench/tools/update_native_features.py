#!/usr/bin/env python3
"""Refresh the focused feature cells only from passing, exact-build live evidence."""
import json,hashlib
from pathlib import Path
root=Path(__file__).resolve().parents[2]; evidence=root/'docs/evidence/2026-09-26-resources-feature-final'
resources=root/'docs/evidence/2026-09-26-resources-final'
automation=root/'docs/evidence/2026-09-26-resources-automation-final'
interaction=root/'docs/evidence/2026-09-26-resources-interaction-final'
p=root/'docs/evidence/2026-09-26-pi-baseline/pi-features.json';d=json.loads(p.read_text())
files={
'go':{'cli':'bench/agent-go/main.go','loop':'bench/agent-go/session.go','context':'bench/agent-go/session.go','interactive':'bench/agent-go/interactive.go'},
'rust':{'cli':'bench/agent-rs/src/main.rs','loop':'bench/agent-rs/src/lib.rs','context':'bench/agent-rs/src/session.rs','interactive':'bench/agent-rs/src/control.rs'},
'c':{'cli':'bench/agent-c/main.c','loop':'bench/agent-c/main.c','context':'bench/agent-c/session.h','interactive':'bench/agent-c/interactive.h'},
'zen':{'cli':'bench/agent-zen/src/main.zen','loop':'bench/agent-zen/src/agent.zen','context':'bench/agent-zen/src/agent.zen','interactive':'bench/agent-zen/src/agent.zen'}}
def ref(path): return {'path':path,'line':1,'sha256':hashlib.sha256((root/path).read_bytes()).hexdigest()}
criteria={'coding_tools':['four_tools'],'live_output':['visible_text_stream','visible_shell_stream'],
'sessions':['session_format','session_permissions','resume_memory','history_grows','refuse_invalid','refuse_malformed_json','refuse_tool_pair','refuse_cwd_mismatch','refuse_concurrent_writer'],
'instructions':['ancestor_instructions','disable_instructions'],'models':['model_switch','export_resume_model'],
'batch':['four_tools'],'export':['export','export_resume_model'],
'branching':['branch_prefix','branch_no_overwrite','branch_reject_user_boundary','branch_independent_continuation','summary_branch_reset'],
'templates':['template_arguments','missing_template'],
'skills':['skill_catalog_lazy','skill_on_demand','manual_skill','missing_skill'],
'compaction':['semantic_summary','summary_preserves_history','summary_resume_recall','summary_invalid_metadata','missing_summary_pair','null_summary']}
findings={
'coding_tools':'A real OpenRouter task invoked all four native tools with paired successful results; independent file and shell-output checks passed.',
'live_output':'Timed output chunks show numbered answer text before the sole model response ended and shell output markers more than 2.5 seconds apart while the command ran.',
'sessions':'A live conversation was saved with private permissions, resumed in a new process and used remembered context. Invalid JSON/version/tool pairs, mismatched workdir and concurrent writers were rejected without changing the snapshot.',
'instructions':'Observed real model requests contained parent then project AGENTS.md instructions; --no-context-files removed both markers.',
'models':'Within one retained conversation, requests changed from openai/gpt-4.1-mini to stealth/space-bunny-alpha and preserved history. Resuming the export without -m restored the alternate model.',
'batch':'A noninteractive real OpenRouter task completed successfully with final output, a successful exit and independently verified file effects.',
'export':'The portable version-1 JSON export reconstructed the live messages and tool results; a new process resumed it and retained the saved model and remembered context.',
'interactive':'Native line-oriented chat retains context across prompts, accepts multiline input, shows model and shell progress, cancels active HTTP/shell work and remains usable afterward. This is a terminal conversation, not Pi’s full-screen editor or terminal UI.',
'compaction':'Explicit /compact generated a summary through a real tool-free model request, preserved the complete stored message list and two latest turns, and restored earlier facts after process restart. Metadata validation and branch reset passed. Automatic threshold-triggered summarization is not implemented.',
'branching':'/history exposes message indices; /branch N FILE creates an independent snapshot at a settled assistant response. A different live continuation retained earlier context while the original remained unchanged. Existing targets and user-message boundaries were rejected. This is file-based branching, not Pi’s tree UI.',
'templates':'Project .pi/prompts templates expanded quoted positional and all-argument substitutions before a real model call. Missing templates were rejected without a request. Supports $1 through $9, $@ and $ARGUMENTS through /template; Pi’s broader substitutions, shortcut commands and global discovery remain absent. Installed native package templates use the same parser; project-local templates take precedence.',
'skills':'New sessions advertised project skill descriptions without instruction bodies; explicit /skill:NAME loaded full instructions for real model calls. Manual-only skills stayed out of the automatic catalog and remained explicitly usable; missing skills were rejected. Scope includes project .pi/skills directories and installed native packages, without global discovery or reload.'}
findings.update({
 'steering':'Live guidance changed the next eligible model turn while a queued follow-up waited for the current turn to settle. Shell and HTTP cancellation were followed by successful work in the same process. Steering and pending queues are in-memory, not crash-durable.',
 'json':'Native --json emitted clean JSONL with increasing sequence numbers, correlated public text and paired tool lifecycle events, exactly one settled outcome per started turn, and independently verified real tool effects. This is the documented native event format, not Pi wire compatibility.',
 'rpc':'Native JSONL RPC accepted prompts, state queries, steering, queued followups and cancellation; recovered from malformed requests and cancelled HTTP/shell work, then drained quit without stdin EOF. This is the native version-1 protocol, not Pi RPC compatibility.',
 'sdk':'A host program in the implementation language created a native agent, subscribed to lifecycle events, performed a real OpenRouter/tool task and disposed the session. The host calls the same in-process agent core; it does not launch the CLI. This is a native API, not Pi SDK compatibility.'})
findings.update({
 'extensions':'With explicit opt-in, native executable manifests registered custom model tools and lifecycle hooks. Real OpenRouter invoked the tool through CLI and SDK; arguments, events, cleanup, failures, cancellation and recovery were inspected. Invocations have bounded output/time and process-group cleanup. These are trusted executable extensions, not Pi TypeScript extensions or custom UI components.',
 'themes':'A real PTY loaded and switched native four-slot #RRGGBB themes during live conversations. Assistant text used the selected colors; invalid selection retained the old palette and off restored plain output. Installed package themes were discovered. This is a terminal palette, not Pi’s full editor/theme surface.',
 'packages':'A SHA-256-pinned native JSON bundle installed without executing scripts or needing an API key. Installed templates, skills, executable extensions and themes worked in real tasks; guarded uninstall removed discovery. Hash/path/duplicate/malformed-resource and modified-uninstall cases were checked. The bundle format is native, not npm, Git package resolution or Pi package.json compatibility.'})
for name,paths in files.items():
 if name=='zen':paths['resources']='bench/agent-zen/src/resources.zen'
 else:
  directory='bench/agent-rs/src' if name=='rust' else 'bench/agent-'+name
  suffix='rs' if name=='rust' else 'h' if name=='c' else 'go'
  for kind in ('extensions','themes','packages'):paths[kind]=directory+'/'+kind+'.'+suffix
results=[]
for name,paths in files.items():
 result_path=evidence/name/'result.json'
 control_path=interaction/name/'result.json'
 automation_path=automation/name/'result.json'
 resource_path=(root/'docs/evidence/2026-09-26-resources-confirmation' if name=='zen' else resources)/name/'result.json';resource=json.loads(resource_path.read_text())
 result=json.loads(result_path.read_text());control=json.loads(control_path.read_text());auto=json.loads(automation_path.read_text());results.append(result)
 for record,path in ((result,result_path),(control,control_path),(auto,automation_path),(resource,resource_path)):
  assert all(record['checks'].values()),(path,[k for k,v in record['checks'].items() if not v])
  for source,sha in record['source_sha256'].items():
   # README can change after a build; native code and build inputs cannot.
   if source.endswith('.md'):continue
   assert ref(source)['sha256']==sha,('stale source',path,source)
  assert hashlib.sha256((path.parent/'harness.py').read_bytes()).hexdigest()==record['harness_sha256'],('harness mismatch',path)
 artifact=next(value for path,value in auto['artifacts'].items() if path.endswith(('minagent-c','minagent-rs','minagent-go','agent-zen')))
 assert result['artifact_sha256']==control['artifact_sha256']==resource['artifact_sha256']==artifact['sha256'],('mixed builds',name)
 for artifact_path,values in auto['artifacts'].items():
  assert ref(artifact_path)['sha256']==values['sha256'],('stale artifact',artifact_path)
  if 'sdk' in artifact_path:assert resource['sdk_artifact_sha256']==values['sha256'],('SDK mismatch',name)
 d['source_inventory'][name]={kind:ref(path) for kind,path in paths.items()}
 for feature in d['features']:
  fid=feature['id'];cell=feature['agents'][name]
  cell['evidence']=[ref(path) for path in dict.fromkeys(paths.values())]
  records=[]
  if fid in criteria:
   assert all(result['checks'].get(k,False) for k in criteria[fid]),(name,fid)
   records=[result_path]
  elif fid in ('interactive','steering'):records=[result_path,control_path]
  elif fid in ('json','rpc','sdk'):records=[automation_path]
  elif fid in ('extensions','themes','packages'):records=[resource_path]
  if fid in ('templates','skills','sdk'):records.append(resource_path)
  if records:
   finding=findings[fid]
   if fid=='sdk':finding+=' '+{'c':'C supports one live SDK session per process; persistence is exposed through the CLI.','go':'Go supports one active Submit per client and independent clients. Callbacks are synchronous.','rust':'Rust exposes AgentSession with an independent ControlHandle and synchronous callbacks.','zen':'Zen subscriptions receive buffered event history after Submit; real-time SDK callback delivery is not implemented.'}[name]
   cell.update(status='Live',verification='The linked native acceptance subset passed through real OpenRouter for this exact artifact; full Pi compatibility is not implied.',finding=finding)
   cell['evidence']=[ref(str(path.relative_to(root))) for path in records]+cell['evidence']
   if fid in ('json','rpc','sdk'):cell['evidence'].append(ref('bench/spec/AUTOMATION.md'))
   if fid in ('extensions','themes','packages','templates','skills','sdk'):cell['evidence'].append(ref('bench/spec/RESOURCES.md'))
  else:
   cell.update(status='Missing',verification='Reviewed native entry points; no acceptance claimed.',finding='The current native agent does not implement this Pi capability: '+feature['feature']+'. SDK callbacks do not constitute an extension loader.' if fid=='extensions' else 'The current native agent does not implement this Pi capability: '+feature['feature']+'.')
d['extraction']='Pi features extracted from pinned documentation; all eleven agents remain represented. Focused native cells verify explicit behavioral subsets, not Pi UI, wire-format or API equivalence.'
d['native_evidence']=['bench/spec/PI_FEATURES.md','bench/spec/AUTOMATION.md','bench/spec/RESOURCES.md','docs/evidence/2026-09-26-resources-final/README.md']
d['live_acceptance']='docs/evidence/2026-09-26-resources-final/acceptance-summary.json'
for feature in d['features']:
 if feature['id']=='extensions':
  feature['feature']='Extend tools and observe events';feature['note']='Pi also supports UI customization; the native executable hook/tool subset does not implement its TypeScript API or UI components.'
 if feature['id']=='packages':
  feature['feature']='Install reusable resource packages';feature['note']='Pi supports npm/Git package distribution. Native agents use pinned local JSON bundles; package-manager and package-format compatibility is not established.'
p.write_text(json.dumps(d,indent=2)+'\n')
(evidence/'summary.json').write_text(json.dumps(results,indent=2)+'\n')
print('Updated 19 verified native acceptance subsets per focused agent; retained all eleven agents.')
