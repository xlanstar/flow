#!/usr/bin/env python3
"""BSP proxy in front of xcode-build-server; buildServer.json (scripts/generate-project.sh --lsp) runs it.

xcode-build-server claims the whole repository, so sourcekit-lsp never opens SwiftPM workspaces for files the
Xcode build does not compile. The proxy narrows its sources to what the FlowMac scheme builds; sourcekit-lsp then
serves package manifests, plugins, and Benchmarks/ from the enclosing Package.swift.

Usage: lsp-build-server.py <xcode-build-server> [args...]
"""

import json
import subprocess
import sys
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
# Directories the FlowMac scheme compiles (project.yml): the app and every package's targets and tests.
PATTERNS = ["Apps/*/Sources", "Packages/*/Sources", "Packages/*/Tests", "Modules/*/Sources", "Modules/*/Tests"]


def sources():
    dirs = sorted(path for pattern in PATTERNS for path in ROOT.glob(pattern) if path.is_dir())
    return [{"uri": path.as_uri() + "/", "kind": 2, "generated": False} for path in dirs]


def read(stream):
    length = None
    while True:
        line = stream.readline()
        if not line:
            return None
        line = line.strip()
        if not line:
            break
        name, _, value = line.decode().partition(":")
        if name.lower() == "content-length":
            length = int(value)
    return json.loads(stream.read(length))


# Each stream has a single writer thread.
def write(stream, message):
    body = json.dumps(message).encode()
    stream.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
    stream.flush()


def main():
    server = subprocess.Popen(sys.argv[1:], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    # Request ids of buildTarget/sources; written by the client thread, read by the server thread.
    pending = set()

    def forward_server():
        while (message := read(server.stdout)) is not None:
            if message.get("id") in pending and "result" in message:
                pending.discard(message["id"])
                for item in message["result"].get("items", []):
                    item["sources"] = sources()
            write(sys.stdout.buffer, message)

    threading.Thread(target=forward_server, daemon=True).start()
    while (message := read(sys.stdin.buffer)) is not None:
        if message.get("method") == "buildTarget/sources":
            pending.add(message["id"])
        write(server.stdin, message)
    server.stdin.close()
    sys.exit(server.wait())


if __name__ == "__main__":
    main()
