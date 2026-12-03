#!/usr/bin/env python3
"""Symbolicates Flow frames in leaks, heap, and malloc_history output (see ../SKILL.md).

  leaks|heap|malloc_history ... | symbolicate.py [--app PATH]

Flow.app is stripped, so these tools print `???  (in Flow)  load address 0x… + 0x…  [0x…]` (-callTree),
`Flow  0x… 0x… + N` (leaks stacks), or `0x… (Flow) ???` (-allBy*; needs the `Load Address:` header, so omit -q).
This resolves them with atos against the dSYMs of --app (default: build/release/Flow.app).
Inlined frames read `inner < outer`. Use the build that wrote the memgraph.
"""

import argparse
import collections
import re
import subprocess
import sys
from pathlib import Path

sys.dont_write_bytecode = True  # importing cpu_profile would leave __pycache__ in the skill
from cpu_profile import find_dwarf

# Groups: binary, load address, pc.
HISTORY = re.compile(r"\?\?\?\s+\(in ([^)]+)\)\s+load address (0x[0-9a-f]+) \+ 0x[0-9a-f]+\s+\[(0x[0-9a-f]+)\]")
STACK = re.compile(r"(?m)^(\s*\d+\s+(\S+)\s+(0x[0-9a-f]+)) (0x[0-9a-f]+) \+ \d+$")
# Main executable only: its load address comes from the report header.
BARE = re.compile(r"(0x[0-9a-f]+) \((\S+)\) \?\?\?")
HEADER = re.compile(r"(?m)^Path:\s+.*/([^/\n]+)\nLoad Address:\s+(0x[0-9a-f]+)")


def binary_path(app, name):
    for path in (app / "Contents" / "MacOS" / name, app / "Contents" / "Frameworks" / f"{name}.framework" / name):
        if path.exists():
            return path
    return None


def uuids(path):
    return set(re.findall(r"UUID: (\S+)", subprocess.run(["dwarfdump", "--uuid", str(path)], capture_output=True, text=True, check=False).stdout))


def resolve(app, frames):
    """{(binary, load, addr): name} for the frames whose binary has a matching dSYM."""
    by_image = collections.defaultdict(set)
    for binary, load, addr in frames:
        by_image[(binary, load)].add(addr)
    names = {}
    for (binary, load), addrs in by_image.items():
        path = binary_path(app, binary)
        dwarf = find_dwarf(path) if path else None
        if dwarf is None:
            continue
        if uuids(dwarf) != uuids(path):
            print(f"warning: {dwarf} does not match {path}; rebuild", file=sys.stderr)
            continue
        addrs = sorted(addrs)
        for i in range(0, len(addrs), 500):
            chunk = addrs[i : i + 500]
            out = subprocess.run(["atos", "-i", "-o", str(dwarf), "-l", load, *chunk], capture_output=True, text=True, check=False)
            for addr, block in zip(chunk, out.stdout.strip("\n").split("\n\n")):
                lines = [re.sub(r" \(in [^)]+\)", "", line) for line in block.splitlines()]
                if lines and lines[0] != addr:
                    names[(binary, load, addr)] = " < ".join(lines)
    return names


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    root = Path(__file__).resolve().parents[4]
    p.add_argument("--app", type=Path, default=root / "build" / "release" / "Flow.app")
    args = p.parse_args()
    text = sys.stdin.read()
    main_binary, main_load = (header := HEADER.search(text)) and header.groups() or (None, None)
    frames = {m.groups() for m in HISTORY.finditer(text)} | {(m[2], m[4], m[3]) for m in STACK.finditer(text)}
    frames |= {(m[2], main_load, m[1]) for m in BARE.finditer(text) if m[2] == main_binary}
    names = resolve(args.app, frames)
    text = BARE.sub(lambda m: f"{m[1]} ({m[2]}) {names[m[2], main_load, m[1]]}" if (m[2], main_load, m[1]) in names else m[0], text)
    text = HISTORY.sub(lambda m: f"{names[m.groups()]}  (in {m[1]})" if m.groups() in names else m[0], text)
    text = STACK.sub(lambda m: f"{m[1]} {names[m[2], m[4], m[3]]}" if (m[2], m[4], m[3]) in names else m[0], text)
    try:
        sys.stdout.write(text)
    except BrokenPipeError:  # `| head` closed the pipe early.
        sys.stderr.close()


if __name__ == "__main__":
    main()
