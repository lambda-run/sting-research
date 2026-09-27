"""Record local agent artifacts and deployment requirements; no model calls."""
import argparse
import hashlib
import json
import re
import subprocess
from pathlib import Path

from footprint import AGENTS
from pi_baseline import PiBaseline

ROOT = Path(__file__).resolve().parents[2]

REQUIREMENTS = {
    'pi': ('No', 'Node.js 22.19+ and the locked npm package tree', 'Host file and shell access; extensions can execute code'),
    'zen': ('No', 'OpenSSL and OS libraries; patched Zen toolchain to rebuild', 'File tools confined; shell unrestricted'),
    'c': ('No', 'OpenSSL, Jansson, nghttp2 and OS libraries', 'File tools confined; shell unrestricted'),
    'rust': ('Yes, OS only', 'libc and libgcc; Rust packages linked into the binary', 'File tools confined; shell unrestricted'),
    'go': ('Yes, OS only', 'libc; Go runtime and standard library bundled', 'File tools confined; shell unrestricted'),
    'nim': ('No', 'OpenSSL loaded at runtime, plus OS libraries', 'File tools confined; shell unrestricted; runtime checks disabled in this build'),
    'ocaml': ('No', 'libcurl and its library dependencies; OCaml runtime bundled', 'File tools confined; shell unrestricted'),
    'elixir': ('No', 'Erlang/OTP runtime; Elixir and Jason packaged in the escript', 'File tools confined; shell unrestricted'),
    'erlang': ('No', 'Erlang/OTP runtime and its standard applications', 'File tools confined; shell unrestricted'),
    'pony': ('No', 'OpenSSL and OS libraries; Pony runtime bundled', 'File tools confined; shell unrestricted'),
    'zig': ('No', 'OpenSSL, nghttp2 and OS libraries', 'File tools confined; shell unrestricted'),
}


def tree_bytes(directory):
    """Apparent regular-file bytes, without following symlinks or double-counting hardlinks."""
    seen=set()
    size=0
    for path in directory.rglob('*'):
        if path.is_symlink() or not path.is_file():
            continue
        stat=path.stat()
        inode=(stat.st_dev,stat.st_ino)
        if inode not in seen:
            size+=stat.st_size
            seen.add(inode)
    return size


def collect():
    evidence=ROOT/'docs/evidence/2026-09-26-pi-baseline'
    runs=[json.loads(line) for line in (evidence/'live/results.jsonl').read_text().splitlines()]
    agents={}
    for agent in [*AGENTS,PiBaseline()]:
        path=agent.artifact.resolve()
        digest=hashlib.sha256(path.read_bytes()).hexdigest()
        hashes={r['artifact_sha256'] for r in runs if r['agent']==agent.name}
        if hashes != {digest}:
            raise ValueError(f'{agent.name}: installed artifact differs from the measured build')
        dynamic=subprocess.run(['readelf','-d',str(path)],text=True,capture_output=True)
        requirements=REQUIREMENTS[agent.name]
        row=dict(artifact=str(path.relative_to(ROOT)),artifact_bytes=path.stat().st_size,
                 artifact_sha256=digest,matches_measured_build=True,
                 linked_libraries=re.findall(r'Shared library: \[(.*?)\]',dynamic.stdout),
                 self_contained=requirements[0],requirements=requirements[1],security=requirements[2])
        if agent.name == 'pi':
            install=ROOT/'bench/baselines/pi/node_modules'
            row['installed_npm_bytes']=tree_bytes(install)
            lock=json.loads((install.parent/'package-lock.json').read_text())
            row['locked_package_entries']=len(lock['packages'])-1
            row['lock_sha256']=hashlib.sha256((install.parent/'package-lock.json').read_bytes()).hexdigest()
            if {r['baseline']['lock_sha256'] for r in runs if r['agent']=='pi'} != {row['lock_sha256']}:
                raise ValueError('Pi dependency lock differs from the measured installation')
            row['size_scope']='Installed npm tree including dependencies and packaged assets; excludes Node, OS libraries, source checkout and caches'
        else:
            row['size_scope']='Agent executable or escript only; excludes separately installed libraries and runtimes'
        agents[agent.name]=row
    return dict(date='2026-09-26',platform='Linux x86-64',agents=agents,
                self_contained_definition='No separately installed language runtime or application libraries; ordinary OS libraries are allowed. Does not mean statically linked, sandboxed or offline.',
                shared_requirements='All need an OS, shell, task tools, certificates, a model endpoint and credentials. Task toolchains are excluded from artifact sizes.',
                sources=['Current artifacts: file sizes, SHA-256 and readelf DT_NEEDED',
                         'Native build manifests and September 24 loaded-file evidence (captures runtime-loaded OpenSSL in Nim)',
                         'Pinned Pi package, lockfile and security documentation',
                         'Native path-confinement checks and shell implementations'],
                security_scope='Execution boundaries and deployment dependencies only; not a vulnerability audit or safety ranking')


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output',type=Path,required=True)
    args=parser.parse_args()
    result=collect()
    args.output.write_text(json.dumps(result,indent=2)+'\n')
    print(f"Recorded {len(result['agents'])} measured builds and their deployment requirements.")
