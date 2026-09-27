"""Render a feature checklist extracted from pinned Pi documentation."""
import json
from html import escape
from pathlib import Path


def feature_section(order, names):
    path=Path(__file__).resolve().parents[2]/'docs/evidence/2026-09-26-pi-baseline/pi-features.json'
    data=json.loads(path.read_text())
    body='''<section id="features"><h2>1. Feature completeness against Pi</h2>
<p>We use <a href="https://pi.dev/">Pi 0.87.1</a> as the feature baseline for all ten native implementations. Feature development currently focuses on Rust, Go, C and Zen. Features link to pinned upstream definitions; statuses link to implementation and acceptance evidence.</p>
<p><strong>Pi baseline:</strong> documented upstream. <strong>Verified:</strong> a native subset passed real OpenRouter checks. Click a cell for its scope; full Pi parity is not implied. <strong>Source:</strong> implemented, live acceptance pending. <strong>Partial:</strong> incomplete acceptance. <strong>Missing:</strong> absent. Documentation versus live evidence is not a quality ranking.</p>
<p>All nineteen listed behaviors now have verified native implementations in Rust, Go, C and Zen, including executable extensions, switchable terminal themes and pinned resource packages. Verified means the stated subset passed; Pi’s full UI, TypeScript APIs and npm/Git package compatibility are not established. Runtime costs for these expanded builds remain unmeasured.</p>
<div class="feature-table table-wrap" tabindex="0" role="region" aria-label="Pi feature comparison; scroll horizontally on small screens"><table>
<caption>All eleven agents remain in the comparison. Rust, Go, C and Zen are the current development focus.</caption><thead><tr><th scope="col">Pi capability</th>'''
    focused=order
    body+=''.join('<th scope="col">'+escape(names[n])+'</th>' for n in focused)
    body+='</tr></thead><tbody>'
    for feature in data['features']:
        body+='<tr><th scope="row"><a href="'+escape(feature['source_url'],quote=True)+'">'+escape(feature['feature'])+'</a></th>'
        for name in focused:
            status=feature['agents'][name]['status']
            label={'Docs':'Baseline','Live':'Verified','Source':'Source'}.get(status,status)
            body+='<td class="status-'+status.lower()+'"><a href="#feature-evidence-'+escape(feature['id'])+'">'+escape(label)+'</a></td>'
        body+='</tr>'
    body+='''</tbody></table></div>
<p class="table-notes">Rust, Go, C and Zen now retain conversations, load project instructions, accept guidance while busy and expose native automation interfaces. Explicit /compact generates a model summary while retaining stored history; automatic summary triggering remains absent. Project resources and installed native packages share the same parsers. Extensions require opt-in and execute trusted host code. The same four tool names do not imply identical schemas or behavior. All eleven implementations remain in the table and detailed evidence below.</p>
<p>You can now package a team skill, prompt, custom tool and palette, then install the same pinned bundle in each focused native agent. <a href="../bench/spec/RESOURCES.md">Resource formats and commands</a> · <a href="evidence/2026-09-26-resources-final/README.md">Why these formats, live checks and remaining limits</a>.</p>
<details><summary>Feature acceptance criteria and evidence for every agent</summary>'''
    for feature in data['features']:
        body+='<details><summary>'+escape(feature['feature'])+'</summary><div id="feature-evidence-'+escape(feature['id'])+'">'
        body+='<p><strong>Acceptance:</strong> '+escape(feature['acceptance'])+'</p><p>'+escape(feature['note'])+'</p>'
        body+='<div class="table-wrap"><table><caption>Per-agent source findings and feature-specific live evidence where available.</caption><thead><tr><th scope="col">Agent</th><th scope="col">Status</th><th scope="col">Finding</th><th scope="col">Evidence</th></tr></thead><tbody>'
        for name in order:
            cell=feature['agents'][name]
            links=[]
            for ref in cell['evidence']:
                url=ref.get('url') or '../'+ref['path']
                label='Pinned Pi documentation' if 'url' in ref else ref['path']+':'+str(ref['line'])
                links.append('<a href="'+escape(url,quote=True)+'">'+escape(label)+'</a>')
            body+='<tr><th scope="row">'+escape(names[name])+'</th><td>'+escape(cell['status'])+'</td><td>'+escape(cell['finding'])+'</td><td>'+'<br>'.join(links)+'</td></tr>'
        body+='</tbody></table></div></div></details>'
    body+='''<p>Review scope: CLI modes, session construction, prompt assembly, tools, output and context lifecycle. Linked live records identify model, artifact and source hashes, checks and observed requests. Historical batch coding results remain in the runtime section; they do not verify saved sessions, steering or other interactive capabilities.</p>
<p><a href="../bench/spec/PI_FEATURES.md">Full acceptance contract and implementation order</a> · <a href="evidence/2026-09-26-pi-baseline/pi-features.json">Download feature definitions, statuses, pinned source links and source hashes</a>.</p></details>
<p><strong>Fleet execution is a separate capability.</strong> Nine native implementations support independent jobs in one process; Zig does not. Pi has no equivalent built-in fleet mode. We do not award feature-completeness points for fleets or count extension examples such as sub-agents as built-in Pi features.</p>
</section>'''
    return body
