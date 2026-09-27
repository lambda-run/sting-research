"""Pinned, unmodified upstream Pi CLI adapter for the live benchmark."""
import hashlib
import json
import shutil
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BASE = ROOT / 'bench/baselines/pi'


class PiBaseline:
    name = 'pi'
    artifact = BASE / 'node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js'

    def command(self, model, prompt):
        return ['node', str(self.artifact), '--offline', '--print', '--mode', 'json',
                '--provider', 'openrouter', '--model', model, '--thinking', 'off',
                '--tools', 'read,write,edit,bash', '--no-session', '--no-extensions',
                '--no-skills', '--no-prompt-templates', '--no-themes',
                '--no-context-files', '--no-approve', '--', prompt]

    def prepare(self, directory, env, model):
        """Isolate settings without writing the credential to disk or argv."""
        config = directory / 'pi-config'
        config.mkdir()
        endpoint = env['OPENROUTER_URL']
        suffix = '/chat/completions'
        if not endpoint.endswith(suffix):
            raise ValueError('Pi baseline requires a chat/completions endpoint')
        provider = {'baseUrl': endpoint[:-len(suffix)], 'api': 'openai-completions',
                    'apiKey': '${OPENROUTER_API_KEY}',
                    'models': [{'id': model, 'reasoning': False, 'input': ['text'],
                                'contextWindow': 128000, 'maxTokens': 8192}]}
        (config / 'models.json').write_text(json.dumps({'providers': {'openrouter': provider}}, indent=2)+'\n')
        env.update(PI_CODING_AGENT_DIR=str(config), PI_OFFLINE='1', PI_TELEMETRY='0')
        # An inherited override must not select another Pi package or session store.
        env.pop('PI_PACKAGE_DIR', None)
        env.pop('PI_CODING_AGENT_SESSION_DIR', None)

    def provenance(self):
        package = json.loads((self.artifact.parents[2] / 'package.json').read_text())
        node = Path(shutil.which('node')).resolve()
        return {'package': package['name'], 'version': package['version'],
                'source_commit': json.loads((BASE / 'upstream.json').read_text())['commit'],
                'lock_sha256': hashlib.sha256((BASE / 'package-lock.json').read_bytes()).hexdigest(),
                'node_version': subprocess.check_output([str(node), '--version'], text=True).strip(),
                'node_sha256': hashlib.sha256(node.read_bytes()).hexdigest(),
                'comparison': 'upstream CLI; own system prompt and tool schemas; solo only',
                'artifact_note': 'CLI JavaScript only; excludes Node and package dependencies'}
