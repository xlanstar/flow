#!/usr/bin/env python3
"""Summarizes an Instruments CPU Profiler (or Time Profiler) trace of Flow from the command line.

  cpu_profile.py signposts [TRACE] [--subsystem NAME]
  cpu_profile.py timeline  [TRACE] [--bin SECONDS] [--threads N]
  cpu_profile.py summary   [TRACE] [--thread REGEX] [--binary REGEX] [--top N] [--width N] [--per SIGNPOST]
  cpu_profile.py tree      [TRACE] --focus REGEX [--thread REGEX] [--depth N] [--min PCT] [--per SIGNPOST]
  cpu_profile.py callers   [TRACE] --focus REGEX [--thread REGEX] [--depth N] [--min PCT] [--per SIGNPOST]

TRACE defaults to tmp/profile/latest.trace (record.sh). Exports are cached in TRACE.cache/ beside the trace.
All commands take --process (default Flow) and --start/--end (seconds from trace start).
--per SIGNPOST adds weight per signpost (e.g. Render = per frame), counted over the same span as the samples.
Rates divide by the span the data actually covers (first to last sample, or first to last signpost of the
subsystem, clipped to --start/--end), not by the recording duration: samples start ~0.4 s late, Flow signposts
~0.7 s late, and signposts can run past the recorded duration.

Weights are CPU cycles (CPU Profiler) or nanoseconds (Time Profiler), summed over samples.
Needs `xcrun xctrace`; set DEVELOPER_DIR to the Xcode whose Instruments is running, if any.
"""

import argparse
import collections
import os
import re
import statistics
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path

SIGNPOST_XPATH = '/trace-toc/run[@number="1"]/data/table[@schema="os-signpost" and not(@category) and not(@subsystem)]'
# Flow's pipeline signposts in pipeline order; others follow alphabetically.
SIGNPOST_ORDER = ("Render", "Present", "Decode", "AudioDecode", "Demux")
HEX = re.compile(r"0x[0-9a-f]+")
LATEST = Path(__file__).resolve().parents[4] / "tmp" / "profile" / "latest.trace"


def cached_export(trace, name, *args):
    """Parsed `xctrace export` output, cached as TRACE.cache/NAME.xml; exported again when the trace is newer."""
    trace = Path(trace).resolve()
    if not trace.exists():
        sys.exit(f"trace not found: {trace} (record one with record.sh)")
    cache = trace.with_name(f"{trace.name}.cache") / f"{name}.xml"
    if not cache.exists() or cache.stat().st_mtime < trace.stat().st_mtime:
        cache.parent.mkdir(exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=cache.parent, suffix=".xml", delete=False) as tmp:
            out = subprocess.run(["xcrun", "xctrace", "export", "--input", str(trace), *args, "--output", tmp.name],
                                 capture_output=True)
        if out.returncode:
            os.unlink(tmp.name)
            sys.exit(f"xctrace export failed ({out.returncode}): {(out.stderr or out.stdout).decode().strip()}")
        os.replace(tmp.name, cache)
    return ET.parse(cache).getroot()


def toc(trace):
    return cached_export(trace, "toc", "--toc")


class Refs:
    """xctrace export writes each value once with `id` and later as `ref`; resolve refs in document order."""

    def __init__(self, root):
        self.ids = {el.attrib["id"]: el for el in root.iter() if "id" in el.attrib}

    def __call__(self, el):
        return self.ids[el.attrib["ref"]] if "ref" in el.attrib else el


def columns(row, ref):
    cols = {}
    for c in row:
        c = ref(c)
        cols.setdefault(c.tag, c)
    return cols


def thread_name(fmt):
    # "Flow.Render (0xf779e) (Flow, pid: 38740)" -> "Flow.Render"; unnamed threads ("Flow (0x…)") keep their tid.
    m = re.match(r"^(.*) \((0x[0-9a-f]+)\)(?: \((.+), pid: \d+\))?$", fmt)
    if not m:
        return fmt
    name, tid, process = m.groups()
    return f"{name} {tid}" if name in (process, "Thread") else name


def in_process(cols, process):
    proc = cols.get("process")
    return proc is not None and (not process or proc.attrib.get("fmt", "").startswith(f"{process} ("))


class Span:
    """Time covered by `times` (first to last), clipped to --start/--end. Times in ns."""

    def __init__(self, times, args, within=None):
        lo, hi = (min(times), max(times)) if times else (0, 0)
        if args.start is not None:
            lo = max(lo, int(args.start * 1e9))
        if args.end is not None:
            hi = min(hi, int(args.end * 1e9))
        if within is not None:
            lo, hi = max(lo, within.start), min(hi, within.end)
        self.start, self.end = lo, max(lo, hi)

    def __contains__(self, t):
        return self.start <= t <= self.end

    @property
    def seconds(self):
        return (self.end - self.start) / 1e9

    def overlap(self, lo, hi):
        """Seconds of [lo, hi) (ns) inside the span."""
        return max(0, min(hi, self.end) - max(lo, self.start)) / 1e9

    def __str__(self):
        return f"{self.start / 1e9:.2f}–{self.end / 1e9:.2f} s ({self.seconds:.2f} s)"


def load_samples(args, within=None):
    """Samples of --process/--thread inside the span: (time ns, thread, weight, frames leaf first, core)."""
    doc = toc(args.trace)
    schema = "cpu-profile" if doc.find(".//table[@schema='cpu-profile']") is not None else "time-profile"
    root = cached_export(args.trace, schema, "--xpath", f'/trace-toc/run[@number="1"]/data/table[@schema="{schema}"]')
    ref = Refs(root)
    rows = [columns(row, ref) for row in root.iter("row")]
    span = Span([int(c["sample-time"].text) for c in rows], args, within)
    thread_re = getattr(args, "thread", None)
    samples, unresolved = [], set()
    for cols in rows:
        t = int(cols["sample-time"].text)
        if t not in span or not in_process(cols, args.process):
            continue
        thread = thread_name(cols["thread"].attrib["fmt"])
        if thread_re and not re.search(thread_re, thread):
            continue
        weight_el = cols.get("cycle-weight") if "cycle-weight" in cols else cols.get("weight")
        weight = int(weight_el.text) if weight_el is not None else 1
        bt = cols.get("tagged-backtrace") if "tagged-backtrace" in cols else cols.get("backtrace")
        frames = []
        for f in bt if bt is not None else ():
            f = ref(f)
            if f.tag != "frame":
                continue
            binary = f.find("binary")
            binary = ref(binary).attrib if binary is not None else {}
            addr = f.attrib.get("addr", "?")
            name = f.attrib.get("name") or addr
            # Unsymbolicated frames are named by their function's start address; keep the pc for atos.
            pc = addr if HEX.fullmatch(name) and "path" in binary else None
            frames.append((name, binary.get("name", "?"), pc))
            if pc:
                unresolved.add((binary["path"], binary.get("load-addr", "0x0"), binary.get("UUID", ""), pc))
        core = cols.get("core")
        samples.append((t, thread, weight, frames, core.attrib.get("fmt", "") if core is not None else ""))
    symbolicate(samples, unresolved)
    unit = "cycles" if schema == "cpu-profile" else "ns"
    return samples, span, unit


def find_dwarf(binary_path):
    """DWARF file of `binary_path` from a dSYM beside its app: <App>.xcarchive/dSYMs (scripts/build.sh) or <App>.app.dSYM."""
    path = Path(binary_path)
    bundle = next((p for p in path.parents if p.suffix in (".app", ".framework")), None)
    app = next((p for p in path.parents if p.suffix == ".app"), None)
    if bundle is None or app is None:
        return None
    for directory in (app.parent / f"{app.stem}.xcarchive" / "dSYMs", app.parent):
        dwarf = directory / f"{bundle.name}.dSYM" / "Contents" / "Resources" / "DWARF" / path.name
        if dwarf.exists():
            return dwarf
    return None


def symbolicate(samples, unresolved):
    """xctrace leaves stripped binaries (scripts/build.sh archives) partly unsymbolicated; resolve the rest with atos."""
    by_binary = collections.defaultdict(set)
    for path, load, uuid, addr in unresolved:
        by_binary[(path, load, uuid)].add(addr)
    names = {}  # (binary name, addr) -> [names, innermost inlined first]
    for (path, load, uuid), addrs in by_binary.items():
        dwarf = find_dwarf(path)
        if dwarf is None:
            continue
        found = subprocess.run(["dwarfdump", "--uuid", str(dwarf)], capture_output=True, text=True).stdout
        if uuid and uuid.upper() not in found.upper():
            print(f"warning: {dwarf} does not match {path} (UUID {uuid}); rebuild or re-record", file=sys.stderr)
            continue
        addrs = sorted(addrs)
        for i in range(0, len(addrs), 500):
            chunk = addrs[i : i + 500]
            out = subprocess.run(["atos", "-i", "-o", str(dwarf), "-l", load, *chunk], capture_output=True, text=True)
            blocks = out.stdout.strip("\n").split("\n\n")
            for addr, block in zip(chunk, blocks):
                resolved = [re.sub(r" \(in [^)]+\).*$", "", line) for line in block.splitlines()]
                if resolved and resolved[0] != addr:
                    names[(Path(path).name, addr)] = resolved
    for i, (t, thread, weight, frames, core) in enumerate(samples):
        expanded = []
        for name, binary, pc in frames:
            expanded.extend((n, binary) for n in names.get((binary, pc), [name]))
        samples[i] = (t, thread, weight, expanded, core)


def load_signposts(args):
    """Intervals {name: [(begin ns, duration ns)]} and events {name: [time ns]} of --subsystem inside the span."""
    root = cached_export(args.trace, "os-signpost", "--xpath", SIGNPOST_XPATH)
    ref = Refs(root)
    rows = [columns(row, ref) for row in root.iter("row")]
    rows = [c for c in rows if "subsystem" in c and c["subsystem"].text == args.subsystem and in_process(c, args.process)]
    # Span of this subsystem only: other subsystems log from time 0, while Flow's signposts reach the trace ~0.7 s in.
    span = Span([int(c["event-time"].text) for c in rows], args)
    opened, intervals, events = {}, collections.defaultdict(list), collections.defaultdict(list)
    for cols in rows:
        t = int(cols["event-time"].text)
        kind = cols["event-type"].text if "event-type" in cols else ""
        name = cols["signpost-name"].text if "signpost-name" in cols else "?"
        key = (name, cols["os-signpost-identifier"].text if "os-signpost-identifier" in cols else "")
        if kind == "Begin":
            opened[key] = t
        elif kind == "End" and key in opened:
            begin = opened.pop(key)
            if begin in span:
                intervals[name].append((begin, t - begin))
        elif kind == "Event" and t in span:
            events[name].append(t)
    return intervals, events, span


def load_costs(args):
    """load_samples plus the --per signpost count over the same span (None without --per)."""
    if not args.per:
        return (*load_samples(args), None)
    intervals, events, sp_span = load_signposts(args)
    times = [begin for begin, _ in intervals.get(args.per, ())] + events.get(args.per, [])
    # Samples start before the subsystem's first signpost; cycles outside its span would inflate the per-signpost cost.
    samples, span, unit = load_samples(args, within=sp_span)
    count = sum(t in span for t in times)
    if not count:
        sys.exit(f"no {args.per} signposts of {args.subsystem} in {span}")
    return samples, span, unit, count


def shorten(name, width):
    """Collapses template arguments, then parameter lists, then cuts the end until `name` fits `width` (0 = no limit)."""
    if not width or len(name) <= width:
        return name
    for pair in ("<>", "()"):
        name = collapse(name, *pair)
        if len(name) <= width:
            return name
    return name[: width - 1] + "…"


def collapse(name, open_, close):
    """`a<b<c>>::f` -> `a<…>::f`. Unbalanced names (`operator<`, `operator->`) are returned unchanged."""
    out, depth, inner = [], 0, 0
    for c in name:
        if c == open_:
            depth += 1
            if depth == 1:
                out.append(c)
                inner = 0
                continue
        elif c == close:
            depth -= 1
            if depth < 0:
                return name
            if depth == 0:
                out.append("…" + c if inner else c)
                continue
        if depth:
            inner += 1
        else:
            out.append(c)
    return name if depth else "".join(out)


def ordered(names):
    return sorted(names, key=lambda n: (SIGNPOST_ORDER.index(n) if n in SIGNPOST_ORDER else len(SIGNPOST_ORDER), n))


def human(n):
    for scale, suffix in ((1e9, "G"), (1e6, "M"), (1e3, "k")):
        if abs(n) >= scale:
            return f"{n / scale:.2f} {suffix}"
    return f"{n:.0f}"


def table(rows, headers, left=()):
    """Right-aligned columns except the indexes in `left` and the last column."""
    widths = [max(len(str(r[i])) for r in [headers, *rows]) for i in range(len(headers))]

    def line(cells):
        out = []
        for i, (c, w) in enumerate(zip(cells, widths)):
            last = i == len(cells) - 1
            out.append(str(c) if last else str(c).ljust(w) if i in left else str(c).rjust(w))
        return "  ".join(out)

    print(line(headers))
    for r in rows:
        print(line(r))


def per_header(args, span, count):
    return f"; {count} {args.per} ({count / span.seconds:.1f}/s)" if count else ""


def cmd_summary(args):
    samples, span, unit, count = load_costs(args)
    total = sum(s[2] for s in samples)
    if not total:
        sys.exit("no samples: was the process busy during the recording?")
    print(f"samples {span}, {len(samples)} samples, total {human(total)} {unit} "
          f"({human(total / span.seconds) if span.seconds else '?'} {unit}/s){per_header(args, span, count)}\n")
    binary = re.compile(args.binary) if args.binary else None

    def top(counter, title, limit):
        print(f"== {title} ==")
        rows = []
        for k, w in counter.most_common(limit):
            name = f"{shorten(k[0], args.width)}  [{k[1]}]" if isinstance(k, tuple) else k
            rows.append((human(w), f"{100 * w / total:.1f}%", *([human(w / count)] if count else []), name))
        table(rows, (unit, "%", *([f"/{args.per}"] if count else []), "name"))
        print()

    threads, cores, binaries, self_fn, incl_fn = (collections.Counter() for _ in range(5))
    for _, thread, w, frames, core in samples:
        threads[thread] += w
        cores["P" if "P Core" in core else "E" if "E Core" in core else "?"] += w
        if frames:
            binaries[frames[0][1]] += w
            if not binary or binary.fullmatch(frames[0][1]):
                self_fn[frames[0]] += w
        for frame in dict.fromkeys(frames):  # dedupe recursion; dict keeps ties in a stable order
            if not binary or binary.fullmatch(frame[1]):
                incl_fn[frame] += w
    in_binary = f" in {args.binary}" if binary else ""
    top(threads, "threads", 30)
    top(cores, "core type", 3)
    top(binaries, "self by binary", 15)
    top(self_fn, f"self (leaf) functions{in_binary}", args.top)
    top(incl_fn, f"inclusive functions{in_binary}", args.top)


def subtree(args, callers):
    samples, span, unit, count = load_costs(args)
    total = sum(s[2] for s in samples)
    focus = re.compile(args.focus)
    trie = {}
    focus_total = 0
    for _, _, w, frames, _ in samples:
        root_first = list(reversed(frames))
        idx = next((i for i, (n, _) in enumerate(root_first) if focus.search(n)), None)
        if idx is None:
            continue
        focus_total += w
        path = list(reversed(root_first[: idx + 1])) if callers else root_first[idx:]
        node = trie
        for name, _ in path[: args.depth + 1]:
            entry = node.setdefault(name, [0, {}])
            entry[0] += w
            node = entry[1]
    if not focus_total:
        sys.exit(f"no samples match --focus {args.focus!r}")
    per = f" = {human(focus_total / count)} {unit}/{args.per}" if count else ""
    print(f"focus {human(focus_total)} {unit}{per} = {100 * focus_total / total:.1f}% of {human(total)} selected "
          f"in {span}{per_header(args, span, count)}\n")
    per_col = f"{'/' + args.per:>10}  " if count else ""
    print(f"{unit:>10}  {per_col}{'%total':>6}  {'%focus':>6}  {'callers' if callers else 'callees'}")

    def walk(node, depth):
        for name, (w, children) in sorted(node.items(), key=lambda kv: -kv[1][0]):
            if 100 * w / focus_total < args.min:
                continue
            per_w = f"{human(w / count):>10}  " if count else ""
            print(f"{human(w):>10}  {per_w}{100 * w / total:5.1f}%  {100 * w / focus_total:5.1f}%  {'  ' * depth}{name}")
            walk(children, depth + 1)

    walk(trie, 0)


def cmd_signposts(args):
    intervals, events, span = load_signposts(args)
    if not intervals and not events:
        sys.exit(f"no {args.subsystem} signposts in {span} (record with --instrument os_signpost)")
    print(f"signposts {span}\n")
    rows = []
    for name in ordered(set(intervals) | set(events)):
        if name in intervals:
            d = sorted(dur for _, dur in intervals[name])
            p95 = d[min(len(d) - 1, int(0.95 * len(d)))]
            rows.append((name, len(d), f"{len(d) / span.seconds:.1f}", f"{statistics.mean(d) / 1e3:.1f}",
                         f"{d[len(d) // 2] / 1e3:.1f}", f"{p95 / 1e3:.1f}", f"{d[-1] / 1e3:.1f}", f"{sum(d) / 1e6:.1f}"))
        if name in events:
            n = len(events[name])
            rows.append((name, n, f"{n / span.seconds:.1f}", "event", "", "", "", ""))
    table(rows, ("name", "count", "/s", "avg µs", "p50 µs", "p95 µs", "max µs", "total ms"), left=(0,))


def cmd_timeline(args):
    intervals, events, sp_span = load_signposts(args)
    samples, cpu_span, unit = load_samples(args)
    if not samples and not intervals and not events:
        sys.exit("nothing to show: no samples or signposts in range")
    step = int(args.bin * 1e9)
    lo = min(s.start for s in (sp_span, cpu_span) if s.seconds) if sp_span.seconds or cpu_span.seconds else 0
    hi = max(sp_span.end, cpu_span.end)
    bins = range(lo - lo % step, hi, step)

    names = ordered(set(intervals) | set(events))
    counts = {n: collections.Counter() for n in names}
    for name in names:
        for t in [b for b, _ in intervals.get(name, ())] + events.get(name, []):
            counts[name][t // step] += 1
    totals, per_thread = collections.Counter(), collections.defaultdict(collections.Counter)
    thread_totals = collections.Counter()
    for t, thread, w, _, _ in samples:
        totals[t // step] += w
        per_thread[thread][t // step] += w
        thread_totals[thread] += w
    threads = [t for t, _ in thread_totals.most_common(args.threads)]

    def short(thread):
        return re.sub(r"^(Flow\.|com\.apple\.(audio\.)?)", "", thread).replace("Main Thread", "Main")

    scale, rate_unit = (1e6, "Mcyc/s") if unit == "cycles" else (1e6, "ms/s")
    # A rate needs most of its bin inside the table's span; edge bins would read low.
    def rate(value, span, b):
        covered = span.overlap(b, b + step)
        return value / covered if covered >= 0.5 * args.bin else None

    rows = []
    for b in bins:
        key = b // step
        sp = [rate(counts[n][key], sp_span, b) for n in names]
        cpu = [rate(totals[key], cpu_span, b)] + [rate(per_thread[t][key], cpu_span, b) for t in threads]
        if not all(v is None for v in sp + cpu):
            rows.append((b, sp, cpu))

    # Decode keeps the content rate even when vsync stalls, so its median is the rate Render should match.
    def median_of(name):
        values = [sp[names.index(name)] for _, sp, _ in rows if sp[names.index(name)] is not None]
        return statistics.median(values) if values else None

    expected = median_of("Decode") if "Decode" in names and "Render" in names else None
    shown = [n for n in ("Render", "Present") if n in names]
    decimals = min(2, max(1, len(f"{args.bin:g}".partition(".")[2])))
    out, checked = [], 0
    for b, sp, cpu in rows:
        rates = [sp[names.index(n)] for n in shown if expected and sp[names.index(n)] is not None]
        checked += bool(rates)
        flag = "!" if any(abs(r - expected) > 0.1 * expected for r in rates) else ""
        out.append([f"{b / 1e9:.{decimals}f}", flag]
                   + ["-" if v is None else f"{v:.0f}" for v in sp]
                   + ["-" if v is None else f"{v / scale:.1f}" for v in cpu])
    headers = ["t s", ""] + [f"{n}/s" for n in names] + [f"{args.process or 'all'} {rate_unit}"] + [short(t) for t in threads]
    print(f"signposts {sp_span}; samples {cpu_span}; bin {args.bin} s; CPU columns in {rate_unit}\n")
    table(out, headers)
    if expected:
        flagged = sum(1 for row in out if row[1])
        print(f"\n! = {' or '.join(f'{n}/s' for n in shown)} more than 10% off the content rate (median Decode/s {expected:.1f}); "
              f"{flagged} of {checked} bins. Analyze only steady bins (--start/--end) or re-record.")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    for name in ("signposts", "timeline", "summary", "tree", "callers"):
        s = sub.add_parser(name)
        s.add_argument("trace", type=Path, nargs="?", default=LATEST, help="default tmp/profile/latest.trace")
        s.add_argument("--process", default="Flow", help="process name (default Flow); '' for all")
        s.add_argument("--start", type=float, help="seconds from trace start; skip startup or a transition")
        s.add_argument("--end", type=float, help="seconds from trace start")
        s.add_argument("--subsystem", default="Flow", help="signpost subsystem (default Flow)")
        if name in ("summary", "tree", "callers"):
            s.add_argument("--thread", help="regex on thread name, e.g. 'Flow.Render'")
            s.add_argument("--per", metavar="SIGNPOST", help="add weight per signpost, e.g. Render for per frame")
        if name == "timeline":
            s.add_argument("--bin", type=float, default=1.0, help="bin width in seconds (default 1)")
            s.add_argument("--threads", type=int, default=4, help="busiest threads to show (default 4)")
        if name == "summary":
            s.add_argument("--top", type=int, default=25)
            s.add_argument("--binary", help="regex on the whole binary name; function tables list only its frames")
            s.add_argument("--width", type=int, default=120, help="shorten function names past N chars (0 = off)")
        if name in ("tree", "callers"):
            s.add_argument("--focus", required=True, help="regex on function name; outermost match is the root")
            s.add_argument("--depth", type=int, default=4)
            s.add_argument("--min", type=float, default=1.0, help="hide nodes below this %% of focus")
    args = p.parse_args()
    args.trace = str(args.trace)
    commands = {
        "signposts": cmd_signposts,
        "timeline": cmd_timeline,
        "summary": cmd_summary,
        "tree": lambda a: subtree(a, False),
        "callers": lambda a: subtree(a, True),
    }
    commands[args.cmd](args)


if __name__ == "__main__":
    main()
