"""Matched native TLS/SSE tasks; requires OPENROUTER_API_KEY in the environment."""
import argparse
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / 'bench/tools'))
import live

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--output', type=Path, required=True)
args = parser.parse_args()
output = args.output.resolve()
output.mkdir(parents=True, exist_ok=False)
live.ENV['ZEN_HTTP2'] = '1'
agents = {a.name: a for a in live.AGENTS if a.name in ('c', 'zen')}
for repeat in range(1, 4):
    for name in ('c', 'zen') if repeat % 2 else ('zen', 'c'):
        live.run(agents[name], 1, 'direct', f'{name}-solo-{repeat}', output)
for name in ('zen', 'c'):
    live.run(agents[name], 12, 'direct', f'{name}-fleet-12', output)
