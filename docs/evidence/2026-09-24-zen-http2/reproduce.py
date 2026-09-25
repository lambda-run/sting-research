"""Run the matched Zen transport checks with OPENROUTER_API_KEY in the environment."""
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
agent = next(a for a in live.AGENTS if a.name == 'zen')
for repeat in range(1, 4):
    for h2 in ('0', '1') if repeat % 2 else ('1', '0'):
        live.ENV['ZEN_HTTP2'] = h2
        live.run(agent, 1, 'direct', f'h{2 if h2 == "1" else 1}-solo-{repeat}', output)
live.ENV['ZEN_HTTP2'] = '1'
live.run(agent, 12, 'direct', 'h2-fleet-12', output)
