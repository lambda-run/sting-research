#!/usr/bin/env python3
"""Native AGENT_SHELL adapter: preserve child bytes/status and publish live output."""
import codecs
import json
import os
import selectors
import subprocess
import sys


def main():
    target = os.environ.get("AGENT_REAL_SHELL", "/bin/bash")
    path = os.environ.get("AGENT_TOOL_EVENTS")
    if not path:
        os.execv(target, [target, *sys.argv[1:]])
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CLOEXEC)
    size = 0
    capped = False

    def event(kind, **data):
        nonlocal size, capped
        if size > 64 * 1024 * 1024:
            if capped:
                return
            capped = True
            kind, data = "tool_output_truncated", {}
        line = (json.dumps(dict(type=kind, pid=os.getpid(), **data)) + "\n").encode()
        os.write(fd, line)
        size += len(line)

    event("shell_start")
    child = subprocess.Popen([target, *sys.argv[1:]], stdin=subprocess.DEVNULL,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    sel = selectors.DefaultSelector()
    for stream, dest in [(child.stdout, 1), (child.stderr, 2)]:
        sel.register(stream, selectors.EVENT_READ, (dest, codecs.getincrementaldecoder("utf-8")("replace")))
    try:
        while sel.get_map():
            for key, _ in sel.select():
                chunk = os.read(key.fd, 8192)
                dest, decoder = key.data
                text = decoder.decode(chunk, final=not chunk)
                if text:
                    event("tool_output", stream="stdout" if dest == 1 else "stderr", delta=text)
                if not chunk:
                    sel.unregister(key.fileobj)
                    key.fileobj.close()
                    continue
                view = memoryview(chunk)
                while view:
                    view = view[os.write(dest, view):]
        code = child.wait()
        event("shell_end", exit=code)
        return code if code >= 0 else 128 - code
    finally:
        sel.close()
        os.close(fd)


if __name__ == "__main__":
    sys.exit(main())
