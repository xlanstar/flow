#!/usr/bin/env bash
# Checks that SDK/abi/layout.json is what SDK/abi/tools/dump-layout prints for the headers, and that against the
# snapshot at $ABI_LAYOUT_BASE (default HEAD; CI sets the parent) FlowStr and FlowTime are unchanged and every other
# struct only gained fields at the end, at or after its previous size: within one FLOW_MODULE_ABI_MAJOR, and always for
# FlowFrameInfo, whose length modules read (docs/architecture/modules.md#sdk). Run by prek.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

readonly SNAPSHOT=SDK/abi/layout.json

dumped="$(SDK/abi/tools/dump-layout)"
if [[ $dumped != "$(<"$SNAPSHOT")" ]]; then
    echo "check-abi-layout: $SNAPSHOT differs from the headers; run SDK/abi/tools/dump-layout > $SNAPSHOT" >&2
    exit 1
fi

base="${ABI_LAYOUT_BASE:-HEAD}"
previous="$(git show "$base:$SNAPSHOT" 2>/dev/null)" || exit 0
python3 - "$base" "$previous" "$dumped" <<'EOF'
import json
import sys

base = sys.argv[1]
old, new = (json.loads(text) for text in sys.argv[2:])
checked = old["structs"].keys() if old["abi_major"] == new["abi_major"] else ["FlowFrameInfo"]
errors = []
for name in checked:
    before, after = old["structs"][name], new["structs"].get(name)
    count = len(before["fields"])
    if after is None:
        errors.append(f"{name} was removed")
    elif name in ("FlowStr", "FlowTime") and after != before:
        errors.append(f"{name} changed; it never changes")
    elif after["fields"][:count] != before["fields"]:
        errors.append(f"{name} changed a field; only append fields")
    elif any(field["offset"] < before["size"] for field in after["fields"][count:]):
        errors.append(f"{name} gained a field before its previous size {before['size']}")
for error in errors:
    print(f"check-abi-layout: {error} (against {base})", file=sys.stderr)
sys.exit(1 if errors else 0)
EOF
