#!/usr/bin/env python3
"""Compare agent-only memory/CPU on identical local TLS HTTP/2 SSE responses.

Requires Python h2 (see requirements-profile.txt) and openssl. No real model or
credential. --binary NAME=PATH is repeatable. Payloads include ignored reasoning
deltas so retained memory can be distinguished from growing answer content.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import socket
import ssl
import subprocess
import tempfile
import threading
import time

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import DataReceived, StreamEnded


def event(delta, finish=None):
    return ('data: ' + json.dumps({'choices': [{'delta': delta, 'finish_reason': finish}]}, separators=(',', ':')) + '\n\n').encode()


def memory(pid):
    try:
        rows = dict(line.split(':', 1) for line in Path(f'/proc/{pid}/smaps_rollup').read_text().splitlines() if ':' in line)
        return int(rows['Pss'].split()[0]), int(rows['Rss'].split()[0])
    except (OSError, KeyError):
        return 0, 0


class Peer:
    def __init__(self, context, payload):
        self.context, self.payload = context, payload
        self.requests, self.error = [], None
        self.listener = socket.socket()
        self.listener.bind(('127.0.0.1', 0))
        self.listener.listen(1)
        self.listener.settimeout(15)
        self.port = self.listener.getsockname()[1]
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()

    def serve(self):
        try:
            raw, _ = self.listener.accept()
            raw.settimeout(15)
            raw.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            with self.context.wrap_socket(raw, server_side=True) as conn:
                assert conn.selected_alpn_protocol() == 'h2'
                h2 = H2Connection(config=H2Configuration(client_side=False))
                h2.initiate_connection()
                conn.sendall(h2.data_to_send())
                bodies, stream = {}, None
                while stream is None:
                    data = conn.recv(65536)
                    if not data:
                        raise EOFError('client closed before request')
                    for e in h2.receive_data(data):
                        if isinstance(e, DataReceived):
                            bodies[e.stream_id] = bodies.get(e.stream_id, b'') + e.data
                            h2.acknowledge_received_data(e.flow_controlled_length, e.stream_id)
                        if isinstance(e, StreamEnded):
                            stream = e.stream_id
                            self.requests.append(json.loads(bodies[stream]))
                    conn.sendall(h2.data_to_send())
                assert self.requests[0].get('stream') is True
                h2.send_headers(stream, [(':status', '200'), ('content-type', 'text/event-stream')])
                offset = 0
                while offset < len(self.payload):
                    available = min(h2.local_flow_control_window(stream), h2.max_outbound_frame_size)
                    if available <= 0:
                        conn.sendall(h2.data_to_send())
                        data = conn.recv(65536)
                        if not data:
                            raise EOFError('client closed during response')
                        h2.receive_data(data)
                        continue
                    part = self.payload[offset:offset + available]
                    offset += len(part)
                    h2.send_data(stream, part, end_stream=offset == len(self.payload))
                    conn.sendall(h2.data_to_send())
                while conn.recv(65536):
                    pass
        except Exception as exc:
            self.error = str(exc)
        finally:
            self.listener.close()


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--binary', action='append', required=True, help='NAME=PATH')
    ap.add_argument('--events', type=int, nargs='+', default=[1000, 100000])
    ap.add_argument('--repeats', type=int, default=3)
    ap.add_argument('--max-pss-kib', type=int, help='Optional agent memory regression budget')
    ap.add_argument('--output', type=Path, required=True)
    args = ap.parse_args()
    if args.repeats < 1 or any(n < 1 for n in args.events):
        ap.error('event counts and repeats must be positive')
    if args.max_pss_kib is not None and args.max_pss_kib < 1:
        ap.error('--max-pss-kib must be positive')
    binaries = [(n, Path(p).resolve()) for n, p in (item.split('=', 1) for item in args.binary)]
    args.output.mkdir(parents=True, exist_ok=False)
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        cert, key = tmp / 'cert.pem', tmp / 'key.pem'
        subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', str(key),
                        '-out', str(cert), '-days', '1', '-subj', '/CN=localhost',
                        '-addext', 'subjectAltName=DNS:localhost'], check=True, capture_output=True)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(cert, key)
        context.set_alpn_protocols(['h2'])
        for count in args.events:
            payload = event({'reasoning': 'ignored reasoning delta'}) * count + event({'content': 'stream verified'}, 'stop') + b'data: [DONE]\n\n'
            for repeat in range(args.repeats):
                # Rotate order so one implementation does not always go first.
                order = binaries[repeat % len(binaries):] + binaries[:repeat % len(binaries)]
                for name, binary in order:
                    d = args.output / f'{name}-{count}-{repeat+1}'
                    d.mkdir()
                    peer = Peer(context, payload)
                    env = dict(os.environ, OPENROUTER_API_KEY='local-test',
                               OPENROUTER_URL=f'https://localhost:{peer.port}/chat',
                               SSL_CERT_FILE=str(cert), ZEN_HTTP2='1')
                    for k in ('OPENAI_API_KEY', 'OPENAI_URL', 'BAI_API_KEY', 'BAI_URL', 'HTTP_TRACE'):
                        env.pop(k, None)
                    peak_pss = peak_rss = samples = 0
                    start = time.monotonic()
                    with (d/'out.txt').open('w') as out:
                        proc = subprocess.Popen(['/usr/bin/time', '-f', '%U %S', '-o', str(d/'cpu.txt'),
                                                 str(binary), '--stream', '-C', str(d.resolve()), 'Reply stream verified.'],
                                                env=env, stdout=out, stderr=subprocess.STDOUT)
                        try:
                            while proc.poll() is None:
                                # /usr/bin/time has one child: the agent. No tools in this workload.
                                children = Path(f'/proc/{proc.pid}/task/{proc.pid}/children')
                                try:
                                    pids = [int(p) for p in children.read_text().split()]
                                except OSError:
                                    pids = []
                                for pid in pids:
                                    pss, rss = memory(pid)
                                    peak_pss, peak_rss = max(peak_pss, pss), max(peak_rss, rss)
                                    samples += 1
                                if time.monotonic() - start > 60:
                                    for pid in pids:
                                        os.kill(pid, 9)
                                    proc.kill()
                                    raise TimeoutError('agent exceeded 60 seconds')
                                time.sleep(.005)
                        finally:
                            proc.wait()
                    wall = time.monotonic() - start
                    peer.thread.join(16)
                    cpu = (d/'cpu.txt').read_text().splitlines()[-1].split()
                    row = {'agent': name, 'events': count, 'repeat': repeat+1,
                           'exit': proc.returncode, 'wall_s': wall, 'cpu_s': sum(map(float, cpu)),
                           'agent_peak_pss_kib': peak_pss, 'agent_peak_rss_kib': peak_rss,
                           'memory_samples': samples, 'response_bytes': len(payload),
                           'artifact_sha256': hashlib.sha256(binary.read_bytes()).hexdigest(),
                           'stream_requested': bool(peer.requests and peer.requests[0].get('stream')),
                           'peer_error': peer.error,
                           'verified': proc.returncode == 0 and not peer.error and not peer.thread.is_alive()
                           and (d/'out.txt').read_text().strip() == 'stream verified'}
                    if args.max_pss_kib is not None:
                        row['memory_budget_passed'] = 0 < peak_pss <= args.max_pss_kib
                    with (args.output/'results.jsonl').open('a') as f:
                        f.write(json.dumps(row)+'\n')
                    print(json.dumps(row), flush=True)
                    if not row['verified']:
                        raise RuntimeError('stream validation failed')
                    if not row.get('memory_budget_passed', True):
                        raise RuntimeError('agent exceeded the memory regression budget')


if __name__ == '__main__':
    main()
