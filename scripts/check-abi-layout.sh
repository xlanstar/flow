#!/usr/bin/env bash
# Checks that SDK/abi/layout.json is what SDK/abi/tools/dump-layout prints for the headers, that every struct but FlowStr,
# FlowTime, and FlowFrameInfo is tagged <name>_r<N>, and against the snapshot at $ABI_LAYOUT_BASE (default HEAD; CI sets the parent):
# - FlowStr and FlowTime are unchanged, whatever the major: they have no tag. Every other struct only gained fields at
#   the end, at or after its previous size: within one FLOW_MODULE_ABI_MAJOR, and always for FlowFrameInfo, whose length
#   modules read.
# - A tagged struct keeps its tag while its size stays, and N goes up when the size changes, whatever the major: one
#   process loads modules of every major. N may skip, since the hook compares with HEAD and CI with the PR's base. A new
#   struct starts at _r1.
# See docs/architecture/modules.md#sdk. `--test` checks these rules against altered snapshots. Run by prek.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

readonly SNAPSHOT=SDK/abi/layout.json

# compare BASE PREVIOUS CURRENT: PREVIOUS is BASE's snapshot, or empty without one. compare --test CURRENT.
compare() {
    python3 - "$@" <<'EOF'
import copy
import json
import re
import sys

# FlowStr and FlowTime never change; Swift SDKs do not import the Shader ABI's FlowFrameInfo.
UNTAGGED = ("FlowStr", "FlowTime", "FlowFrameInfo")


def revision(name, tag):
    match = re.fullmatch(re.escape(name) + r"_r([1-9][0-9]*)", tag)
    return int(match[1]) if match else None


def appended_only(name, before, after):
    count = len(before["fields"])
    if name in ("FlowStr", "FlowTime") and any(after[key] != before[key] for key in ("size", "alignment", "fields")):
        return [f"{name} changed; it never changes"]
    if after["fields"][:count] != before["fields"]:
        return [f"{name} changed a field; only append fields"]
    if any(field["offset"] < before["size"] for field in after["fields"][count:]):
        return [f"{name} gained a field before its previous size {before['size']}"]
    return []


def check(old, new):
    errors = []
    for name, after in new["structs"].items():
        if name in UNTAGGED and after["tag"] != name:
            errors.append(f"{name} is tagged {after['tag']}; tag it {name}")
        elif name not in UNTAGGED and revision(name, after["tag"]) is None:
            errors.append(f"{name} is tagged {after['tag']}; tag it {name}_r<N>, N from 1")
    if old is None:
        return errors
    same_major = old["abi_major"] == new["abi_major"]
    for name, before in old["structs"].items():
        after = new["structs"].get(name)
        layout_checked = same_major or name in UNTAGGED
        if after is None:
            errors += [f"{name} was removed"] if layout_checked else []
            continue
        if layout_checked:
            errors += appended_only(name, before, after)
        # Snapshots before tags have none.
        if name in UNTAGGED or "tag" not in before:
            continue
        previous = revision(name, before["tag"]) or 0
        if after["size"] == before["size"] and after["tag"] != before["tag"]:
            errors.append(f"{name} is tagged {after['tag']} with its size unchanged; keep {before['tag']}")
        elif after["size"] != before["size"] and (revision(name, after["tag"]) or 0) <= previous:
            errors.append(f"{name} changed size from {before['size']} to {after['size']}; tag it {name}_r{previous + 1}")
    for name in new["structs"].keys() - old["structs"].keys() - set(UNTAGGED):
        if new["structs"][name]["tag"] != f"{name}_r1":
            errors.append(f"{name} is new; tag it {name}_r1")
    return errors


def test(snapshot):
    def grown(layout, tag, major=0):
        changed = copy.deepcopy(layout)
        host = changed["structs"]["FlowHost"]
        host["fields"].append({"name": "extra", "offset": host["size"]})
        host["size"] += 8
        host["tag"] = tag
        changed["abi_major"] += major
        return changed

    def edited(layout, name, major=0, **values):
        changed = copy.deepcopy(layout)
        changed["structs"][name] = {**changed["structs"].get(name, {"size": 8, "alignment": 4, "fields": []}), **values}
        changed["abi_major"] += major
        return changed

    # Cases name FlowHost's revisions from the snapshot's, so they hold after FlowHost grows.
    host = snapshot["structs"]["FlowHost"]
    n = revision("FlowHost", host["tag"])
    str_size = snapshot["structs"]["FlowStr"]["size"]

    untagged = copy.deepcopy(snapshot)
    for layout in untagged["structs"].values():
        del layout["tag"]
    # (case, previous, current, passes)
    cases = [
        ("unchanged", snapshot, snapshot, True),
        ("no base", None, snapshot, True),
        ("base before tags", untagged, snapshot, True),
        ("grown, tag bumped", snapshot, grown(snapshot, f"FlowHost_r{n + 1}"), True),
        ("grown in a new major, tag bumped", snapshot, grown(snapshot, f"FlowHost_r{n + 1}", major=1), True),
        ("grown, revision skipped", snapshot, grown(snapshot, f"FlowHost_r{n + 2}"), True),
        ("new struct at _r1", snapshot, edited(snapshot, "FlowNew", tag="FlowNew_r1"), True),
        ("grown, tag kept", snapshot, grown(snapshot, host["tag"]), False),
        ("grown in a new major, tag kept", snapshot, grown(snapshot, host["tag"], major=1), False),
        ("grown, revision lowered", edited(snapshot, "FlowHost", tag=f"FlowHost_r{n + 1}"), grown(snapshot, host["tag"]), False),
        ("tag bumped, size kept", snapshot, edited(snapshot, "FlowHost", tag=f"FlowHost_r{n + 1}"), False),
        ("FlowStr grown in a new major", snapshot, edited(snapshot, "FlowStr", major=1, size=str_size + 8), False),
        ("untagged", None, edited(snapshot, "FlowHost", tag="FlowHost"), False),
        ("revision 0", None, edited(snapshot, "FlowHost", tag="FlowHost_r0"), False),
        ("FlowStr tagged", None, edited(snapshot, "FlowStr", tag="FlowStr_r1"), False),
        ("new struct at _r2", snapshot, edited(snapshot, "FlowNew", tag="FlowNew_r2"), False),
        ("field moved", snapshot, edited(snapshot, "FlowHost", fields=snapshot["structs"]["FlowHost"]["fields"][1:]), False),
    ]
    wrong = [case for case, old, new, passes in cases if (not check(old, new)) != passes]
    for case in wrong:
        print(f"check-abi-layout --test: {case}: expected the opposite result", file=sys.stderr)
    return 1 if wrong else 0


if sys.argv[1] == "--test":
    sys.exit(test(json.loads(sys.argv[2])))
base, previous, current = sys.argv[1:]
errors = check(json.loads(previous) if previous else None, json.loads(current))
for error in errors:
    print(f"check-abi-layout: {error} (against {base})", file=sys.stderr)
sys.exit(1 if errors else 0)
EOF
}

if [[ ${1:-} == --test ]]; then
    compare --test "$(<"$SNAPSHOT")"
    exit
fi

dumped="$(SDK/abi/tools/dump-layout)"
if [[ $dumped != "$(<"$SNAPSHOT")" ]]; then
    echo "check-abi-layout: $SNAPSHOT differs from the headers; run SDK/abi/tools/dump-layout > $SNAPSHOT" >&2
    exit 1
fi

base="${ABI_LAYOUT_BASE:-HEAD}"
previous="$(git show "$base:$SNAPSHOT" 2>/dev/null)" || previous=""
compare "$base" "$previous" "$dumped"
