#!/usr/bin/env bash
# Fails if the executable links an -Osize target's object before an -O one (docs/architecture/packages.md#optimization-levels).
# Run by `scripts/bench.sh size` on the archive's link map.
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: scripts/check-link-order.sh <link-map>

Reads the -Osize targets from every Package.swift and the object order from <link-map>'s "# Object files:".
The linker keeps the first of the same-named specializations, so -O objects must all come first.
USAGE
}

case "${1:-}" in
    -h | --help) usage; exit 0 ;;
    "" | -*) usage >&2; exit 64 ;;
esac
[[ $# -eq 1 ]] || { usage >&2; exit 64; }
map="$1"
root="$(cd "$(dirname "$0")/.." && pwd)"

# Targets whose block passes -Osize, directly or through a `let` that does.
size_targets() {
    awk '
        /^let [A-Za-z]+.*"-Osize"/ { split($2, parts, ":"); vars[parts[1]] = 1; next }
        /\.(target|executableTarget|testTarget)\(/ { name = ""; in_target = ($0 !~ /testTarget/) }
        in_target && name == "" && match($0, /name: "[^"]+"/) { name = substr($0, RSTART + 7, RLENGTH - 8) }
        in_target && name != "" {
            hit = /"-Osize"/
            for (var in vars) if (index($0, var)) hit = 1
            if (hit) print name
        }
    ' "$@" | sort -u
}

osize=" $(size_targets "$root"/Packages/*/Package.swift "$root"/Modules/*/Package.swift | xargs) "
[[ $osize != "  " ]] || { echo "check-link-order: no -Osize target found" >&2; exit 1; }

first_size=""
late=""
order=""
while IFS= read -r object; do
    name="$(basename "$object" .o)"
    if [[ $osize == *" $name "* ]]; then
        first_size="${first_size:-$name}"
        order+=" *$name"
    else
        [[ -z $first_size ]] || late+=" $name"
        order+=" $name"
    fi
done < <(awk '/^# Object files:/ { on = 1; next } /^# / { on = 0 } on && /^\[/ && /\.o$/ {
    sub(/^\[ *[0-9]+\] /, ""); n = split($0, p, "/"); if (p[n] ~ /^Flow/) print p[n] }' "$map")
[[ -n $first_size ]] || { echo "check-link-order: no -Osize object in $map" >&2; exit 1; }
[[ -n $late ]] || exit 0

cat >&2 <<EOF
check-link-order: -O objects link after the -Osize $first_size:$late
The linker keeps the first copy of a specialization that several modules share, so the data plane would call the
-Osize copy. Keep KEEP_PRIVATE_EXTERNS=YES and this check; fix the order (docs/architecture/packages.md#optimization-levels).

Link order (* = -Osize; from Package.swift: $(size_targets "$root"/Packages/*/Package.swift "$root"/Modules/*/Package.swift | xargs)):
 $order

Xcode links the app's dependencies (project.yml, FlowMac) in order, each right before the dependencies it brings in
that are not linked yet; FlowComposition brings in its own in their Package.swift order. To fix:
  - In Packages/Composition/Package.swift, list FlowComposition's -O dependencies before its -Osize ones.
  - An -O target that depends on an -Osize one (FlowEngine -> FlowController) pulls it in right after itself: list
    it last among the -O ones. Two such targets cannot both be last; ask before changing either's optimization.
  - In project.yml, list FlowMac's -O package dependencies before its -Osize ones.
Verify with scripts/bench.sh size.
EOF
exit 1
