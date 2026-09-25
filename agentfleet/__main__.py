"""Interactive, print, JSONL and RPC entry points for every native engine."""
import argparse
import codecs
import glob
import json
import os
from pathlib import Path
import re
import select
import shlex
import sys
import termios
import threading
import tty

from .runtime import DEFAULT_MODEL, ENGINES, ROOT, Runner, Session


def safe(text):
    # Model/tool output must not execute terminal escape sequences.
    return re.sub(r"[\x00-\x08\x0b-\x1f\x7f-\x9f]", "", str(text))


def load_local_env():
    path = ROOT / ".env.openrouter"
    if path.is_file():
        for line in path.read_text().splitlines():
            fields = shlex.split(line, comments=True)
            if fields and fields[0] == "export":
                fields = fields[1:]
            if len(fields) == 1 and "=" in fields[0]:
                key, value = fields[0].split("=", 1)
                if key in {"OPENROUTER_API_KEY", "OPENROUTER_URL", "MODEL", "REASONING_EFFORT"}:
                    os.environ[key] = value


class Display:
    def __init__(self, mode):
        self.mode = mode
        self.lock = threading.RLock()
        self.thinking = False
        self.expanded = False
        self.tools = {}
        self.editing = False
        self.line = ""
        self.prompt = "agent> "
        self.partial = False
        self.prompt_drawn = False

    def redraw(self):
        with self.lock:
            if self.editing:
                if self.partial and not self.prompt_drawn:
                    sys.stderr.write("\n")
                    self.partial = False
                sys.stderr.write("\r\x1b[2K" + self.prompt + safe(self.line))
                sys.stderr.flush()
                self.prompt_drawn = True

    def write(self, text, diagnostic=False):
        with self.lock:
            if self.prompt_drawn:
                self.prompt_drawn = False
                sys.stderr.write("\r\x1b[2K")
                sys.stderr.flush()
            target = sys.stderr if diagnostic else sys.stdout
            target.write(safe(text))
            target.flush()
            self.partial = not text.endswith("\n")
            # Preserve streaming lines; the input editor is redrawn on the next keystroke.
            if not self.partial:
                self.redraw()

    def __call__(self, event):
        with self.lock:
            if self.mode in ("json", "rpc"):
                print(json.dumps(event, ensure_ascii=False), flush=True)
                return
            kind = event["type"]
            if kind == "text_delta":
                self.write(event["delta"])
            elif kind == "thinking_delta" and self.thinking:
                self.write(event["delta"], True)
            elif kind == "message_end":
                self.write("\n")
            elif kind == "tool_start":
                self.tools[event["id"]] = dict(event)
                self.write(f"\n[{event['name']}] {event['arguments'][:240]}\n", True)
            elif kind == "tool_end":
                self.tools.setdefault(event["id"], {}).update(event)
                if self.expanded and event["name"] != "bash":
                    self.write(str(event["result"]) + "\n", True)
                # Bounded UI cache; durable full capped results are in the session file.
                while len(self.tools) > 32:
                    del self.tools[next(iter(self.tools))]
            elif kind == "tool_output":
                self.write(event["delta"], True)
            elif kind in ("error", "cancelled", "progress", "retry", "compaction_start", "compaction_end", "queue_returned", "tool_output_truncated"):
                self.write("\n[" + kind + "] " + json.dumps({k: v for k, v in event.items() if k not in ("type", "seq", "session")}) + "\n", True)
            elif kind == "agent_end":
                usage = event.get("usage", {})
                cost = f"${usage['cost']:.6f}" if "cost" in usage else "cost unavailable"
                self.write(f"\n[{event['engine']} · exit {event['exit']} · context {event['context_bytes']:,} bytes · tokens {usage.get('total_tokens', 'unavailable')} · {cost}]\n", True)

    def show_tools(self):
        for tool in list(self.tools.values()):
            self.write(f"\n[{tool.get('name')}] {tool.get('arguments', '')}\n{tool.get('result', '(running)')}\n", True)


class Controller:
    def __init__(self, session, display, context_bytes=120000):
        self.display, self.session = display, session
        self.context_bytes = context_bytes
        self.worker = None
        self.exit = 0
        self.make_runner()

    def make_runner(self):
        self.runner = Runner(self.session, self.display, context_bytes=self.context_bytes)

    def busy(self):
        return self.worker is not None and self.worker.is_alive()

    def start(self, text):
        def run():
            try:
                self.exit = self.runner.run(text)
            except Exception as error:
                self.exit = 1
                self.runner.emit("error", message=str(error))
        self.runner.accepting = True
        self.worker = threading.Thread(target=run)
        self.worker.start()

    def state(self):
        usage = {}
        for node in self.session.nodes:
            for key, value in node.get("usage", {}).items():
                if isinstance(value, (int, float)) and not isinstance(value, bool):
                    usage[key] = usage.get(key, 0) + value
        return dict(id=self.session.id, file=str(self.session.path), engine=self.session.engine,
                    model=self.session.model, reasoning=self.session.reasoning, busy=self.busy(),
                    head=self.session.head, context_bytes=len(json.dumps(self.session.context()).encode()), usage=usage)

    def command(self, name, value=""):
        if name == "cancel":
            self.runner.cancel()
            return {}
        if name == "state":
            return self.state()
        if name == "steer":
            if self.busy():
                if not self.runner.steer(value):
                    self.worker.join()
                    self.start(value)
            else:
                self.start(value)
            return {}
        if name == "follow_up":
            if self.busy():
                if not self.runner.follow_up(value):
                    self.worker.join()
                    self.start(value)
            else:
                self.start(value)
            return {}
        if name == "prompt":
            if self.busy():
                raise ValueError("already running; use steer or follow_up")
            self.start(value)
            return {}
        if self.busy():
            raise ValueError("wait for completion or cancel before changing session settings")
        if name == "model":
            if not value.strip():
                return {"model": self.session.model}
            self.session.model = value.strip()
            self.session.reasoning = "low" if self.session.model == DEFAULT_MODEL else ""
        elif name == "thinking":
            if value not in ("", "none", "minimal", "low", "medium", "high", "xhigh", "max"):
                raise ValueError("thinking: none, minimal, low, medium, high, xhigh, max (provider support varies)")
            self.session.reasoning = value
        elif name == "name":
            self.session.name = value
        elif name == "tree":
            return {"head": self.session.head, "nodes": [dict(id=n["id"], parent=n["parent"], role=n.get("message", {}).get("role", "compaction"), preview=str(n.get("message", {}).get("content", ""))[:100]) for n in self.session.nodes]}
        elif name in ("branch", "fork"):
            self.session.branch(value or self.session.head)
        elif name == "export":
            self.session.export(value)
            return {"file": value}
        elif name == "compact":
            self.runner.compact(force=True)
        elif name == "resume":
            candidate = Session.load(value)
            if candidate.cwd != self.session.cwd:
                raise ValueError("session belongs to another directory; launch with its -C directory")
            self.session = candidate
            self.make_runner()
        elif name == "new":
            self.session = Session(self.session.cwd, self.session.engine, self.session.model)
            self.make_runner()
        elif name == "sessions":
            return {"files": sorted(str(p) for p in self.session.path.parent.glob("*.json"))}
        else:
            raise ValueError("unknown command: " + name)
        self.session.save()
        return self.state()

    def submit(self, text, follow=False):
        text = text.strip()
        if not text:
            return True
        if text in ("/quit", "/exit"):
            self.runner.cancel()
            return False
        if text == "/help":
            self.display.write("/model ID /thinking LEVEL /session /sessions /resume PATH /new\n/tree /branch NODE /fork /name NAME /export FILE /compact /tools /cancel /quit\nEnter while running: steer; Alt+Enter: follow-up; Escape: cancel; Ctrl+T: thinking; Ctrl+O: tool output.\n", True)
            return True
        if text == "/tools":
            self.display.show_tools()
            return True
        try:
            if text.startswith("/"):
                name, _, value = text[1:].partition(" ")
                result = self.command("state" if name == "session" else name, value)
                self.display.write(json.dumps(result, indent=2) + "\n", True)
            else:
                self.command("follow_up" if follow else "steer", text)
        except Exception as error:
            self.display.write(str(error) + "\n", True)
        return True


def terminal(controller):
    display = controller.display
    if not sys.stdin.isatty():
        for line in sys.stdin:
            if not controller.submit(line.rstrip("\n")):
                break
        return
    fd = sys.stdin.fileno()
    old = termios.tcgetattr(fd)
    history, pos = [], 0
    decoder = codecs.getincrementaldecoder("utf-8")("replace")
    try:
        tty.setcbreak(fd)
        display.editing = True
        display.redraw()
        while True:
            raw = os.read(fd, 1)
            if not raw:
                break
            ch = decoder.decode(raw)
            if not ch:
                continue
            follow = False
            if ch == "\x1b":
                seq = b""
                while select.select([fd], [], [], .04)[0]:
                    seq += os.read(fd, 1)
                    if len(seq) >= 3 or seq in (b"\r", b"\n", b"[A", b"[B"):
                        break
                if seq in (b"\r", b"\n"):
                    ch, follow = "\n", True
                elif seq in (b"[A", b"[B"):
                    pos = max(0, min(len(history), pos + (-1 if seq == b"[A" else 1)))
                    display.line = history[pos] if pos < len(history) else ""
                    display.redraw()
                    continue
                else:
                    controller.runner.cancel()
                    continue
            if ch == "\x04":
                controller.runner.cancel()
                break
            if ch == "\x14":
                display.thinking = not display.thinking
                continue
            if ch == "\x0f":
                display.expanded = not display.expanded
                if display.expanded:
                    display.show_tools()
                continue
            if ch in ("\r", "\n"):
                text, display.line = display.line, ""
                display.write("\n", True)
                if text:
                    history.append(text)
                    pos = len(history)
                if not controller.submit(text, follow):
                    break
            elif ch in ("\x7f", "\b"):
                display.line = display.line[:-1]
            elif ch == "\t":
                prefix = display.line.split(" ")[-1]
                matches = glob.glob(str(Path(controller.session.cwd) / (prefix.lstrip("@") + "*")))
                if len(matches) == 1:
                    value = os.path.relpath(matches[0], controller.session.cwd)
                    display.line = display.line[:-len(prefix)] + ("@" if prefix.startswith("@") else "") + value
            elif ch.isprintable():
                display.line += ch
            display.redraw()
    finally:
        display.editing = False
        termios.tcsetattr(fd, termios.TCSADRAIN, old)
        sys.stderr.write("\n")


def main():
    if "--no-local-env" not in sys.argv:
        load_local_env()
    parser = argparse.ArgumentParser(description="Streaming sessions for ten native coding agents")
    parser.add_argument("--stream", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--no-local-env", action="store_true", help="use inherited credentials instead of repository .env.openrouter")
    parser.add_argument("--agent", "--engine", choices=ENGINES, default="zen")
    parser.add_argument("-C", default=os.getcwd())
    parser.add_argument("--model", default=os.environ.get("MODEL", DEFAULT_MODEL))
    parser.add_argument("--thinking", default=os.environ.get("REASONING_EFFORT"))
    parser.add_argument("--mode", choices=("interactive", "print", "json", "rpc"), default="interactive")
    parser.add_argument("-p", "--prompt")
    parser.add_argument("--session", type=Path, help="resume an existing session file")
    parser.add_argument("--continue", dest="continue_", action="store_true")
    parser.add_argument("--context-bytes", type=int, default=120000)
    parser.add_argument("words", nargs="*")
    args = parser.parse_args()
    if not Path(args.C).is_dir():
        parser.error("-C must be an existing directory")
    if args.context_bytes < 4096:
        parser.error("--context-bytes must be at least 4096")
    session = Session(args.C, args.agent, args.model)
    if args.continue_:
        files = sorted(session.path.parent.glob("*.json"), key=lambda p: p.stat().st_mtime)
        if files:
            args.session = files[-1]
    if args.session:
        session = Session.load(args.session)
        if session.cwd != str(Path(args.C).resolve()):
            parser.error("session directory differs from -C")
    if args.thinking is not None:
        session.reasoning = args.thinking
    display = Display(args.mode)
    controller = Controller(session, display, args.context_bytes)
    prompt = args.prompt or " ".join(args.words)
    try:
        if args.mode == "rpc":
            for line in sys.stdin:
                ident = None
                try:
                    request = json.loads(line)
                    ident = request.get("id")
                    result = controller.command(request["command"], request.get("text", ""))
                    display(dict(type="response", id=ident, ok=True, result=result))
                except Exception as error:
                    display(dict(type="response", id=ident, ok=False, error=str(error)))
        elif prompt:
            controller.start(prompt)
            controller.worker.join()
        elif args.mode == "interactive":
            display.write(f"{session.engine} · {session.model} · {session.cwd}\n/help for controls. Session: {session.path}\n", True)
            terminal(controller)
        else:
            parser.error("print/json mode requires a prompt")
    except KeyboardInterrupt:
        controller.runner.cancel()
    finally:
        if controller.worker:
            controller.worker.join()
    return controller.exit


if __name__ == "__main__":
    sys.exit(main())
