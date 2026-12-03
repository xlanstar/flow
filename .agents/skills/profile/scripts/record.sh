#!/usr/bin/env bash
# Records an Instruments trace or memgraph snapshots of Flow during playback (see ../SKILL.md).
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: record.sh [options]

Opens MEDIA in APP, waits WARMUP seconds, brings it to the front with only a corner on screen, then attaches
xctrace for SECONDS and puts the window back. Prints the trace path and links tmp/profile/latest.trace to it.
Keep WARMUP + SECONDS shorter than the clip, or pass --reopen.

  --app PATH         Flow.app bundle (default: build/release/Flow.app from scripts/build.sh)
  --file PATH        Media file (default: Benchmarks/Corpus/Generated/bench-1080p30-h264.mp4)
  --seconds N        Recording length (default: 10)
  --warmup N         Seconds of playback before recording (default: 3)
  --template NAME    Instruments template (default: CPU Profiler)
  --high-frequency   CPU Profiler samples every 100k cycles instead of 1M (about 7x more samples)
  --background       Do not bring the app to the front or move it (measures the occluded or inactive window)
  --reopen N         Reopen MEDIA N times, evenly spaced over SECONDS (session teardown, leaks)
  --memgraph         Instead of xctrace, write memgraphs at the start and end of SECONDS; prints both paths
  --malloc-stacks M  MallocStackLogging at launch: lite, full, or off (default: lite with --memgraph, else off)
  --output PATH      Trace path, or memgraph stem PATH-{start,end}.memgraph (default: tmp/profile/<app>-<time>)
USAGE
}

root="$(cd "$(dirname "$0")/../../../.." && pwd)"
app="$root/build/release/Flow.app"
file="$root/Benchmarks/Corpus/Generated/bench-1080p30-h264.mp4"
seconds=10
warmup=3
template="CPU Profiler"
high_frequency=false
foreground=true
reopen=0
memgraph=false
malloc_stacks=""
output=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --app) app="$2"; shift ;;
        --file) file="$2"; shift ;;
        --seconds) seconds="$2"; shift ;;
        --warmup) warmup="$2"; shift ;;
        --template) template="$2"; shift ;;
        --high-frequency) high_frequency=true ;;
        --background) foreground=false ;;
        --reopen) reopen="$2"; shift ;;
        --memgraph) memgraph=true ;;
        --malloc-stacks) malloc_stacks="$2"; shift ;;
        --output) output="$2"; shift ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; exit 64 ;;
    esac
    shift
done

die() { echo "record: $*" >&2; exit 1; }
[[ -d $app ]] || die "app not found: $app (scripts/build.sh)"
[[ -f $file ]] || die "media not found: $file (scripts/make-fixtures.sh --bench)"
# LaunchServices runs the resolved path, which pgrep matches below.
app="$(cd "$app" && pwd -P)"
[[ -n $malloc_stacks ]] || { $memgraph && malloc_stacks=lite || malloc_stacks=off; }
case "$malloc_stacks" in
    lite) launch_env=(--env MallocStackLogging=lite) ;;
    full) launch_env=(--env MallocStackLogging=full) ;;
    off) launch_env=() ;;
    *) die "--malloc-stacks must be lite, full, or off" ;;
esac

# xctrace that cannot attach (a DTServiceHub from another Xcode, or an Xcode older than macOS) fails
# at once with "Cannot find process"; try the hub's Xcode, then installed ones, newest first.
developer_dirs=()
if [[ -n ${DEVELOPER_DIR:-} ]]; then
    developer_dirs=("$DEVELOPER_DIR")
else
    hub="$(pgrep -lf 'DVTInstrumentsFoundation.framework/Resources/DTServiceHub' | awk 'NR == 1 { print $2 }' || true)"
    [[ -n $hub ]] && developer_dirs+=("${hub%%/Contents/*}/Contents/Developer")
    while IFS= read -r xcode; do
        developer_dirs+=("$xcode/Contents/Developer")
    done < <(
        for xcode in /Applications/Xcode*.app; do
            version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$xcode/Contents/Info.plist" 2> /dev/null)" \
                && echo "$version $xcode"
        done | sort -t. -k1,1nr -k2,2nr -k3,3nr | cut -d' ' -f2-
    )
    developer_dirs+=("$(xcode-select -p)")
fi

plist="$app/Contents/Info.plist"
bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")"
executable="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$plist")"
name="$(basename "$app" .app)"
mkdir -p "$root/tmp/profile"
[[ -n $output ]] || output="$root/tmp/profile/$name-$(date +%H%M%S)$($memgraph || echo .trace)"
[[ $output == /* ]] || output="$PWD/$output"

# Match this binary only: other builds share the executable name, and a bare prefix would match `Flow Helper`.
binary="$app/Contents/MacOS/$executable"
# shellcheck disable=SC2001 # escapes a whole set of characters, which ${//} cannot
binary_re="^$(sed 's/[][\.*^$+?(){}|]/\\&/g' <<< "$binary")( |\$)"

# LaunchServices fails with -600 (procNotFound) while a quitting instance is still registered.
open_app() {
    local out
    for _ in $(seq 10); do
        out="$(open "$@" 2>&1)" && return 0
        [[ $out == *"error -600"* ]] || break
        sleep 0.5
    done
    echo "$out" >&2
    return 1
}

window_position=""
# A corner left on screen keeps the window unoccluded, so the display link keeps running, and the rest out of the way.
system_events() {
    osascript -e "tell application \"System Events\" to tell (first process whose unix id is $pid) to $1" 2> /dev/null
}
park_window() {
    local right bottom
    if ! window_position="$(system_events 'get position of window 1')"; then
        window_position=""
        echo "record: cannot move the window (grant the terminal Accessibility access); recording in place" >&2
        return 0
    fi
    # Bottom-right of the menu bar screen's visible frame, in System Events coordinates (top-left origin).
    # shellcheck disable=SC2016 # JavaScript template literal, not shell
    if ! read -r right bottom < <(osascript -l JavaScript -e 'ObjC.import("AppKit");
        const s = $.NSScreen.screens.objectAtIndex(0), f = s.frame, v = s.visibleFrame;
        `${v.origin.x + v.size.width} ${f.size.height - v.origin.y}`;'); then
        window_position=""
        echo "record: cannot read the screen size; recording in place" >&2
        return 0
    fi
    system_events "set position of window 1 to {$((right - 320)), $((bottom - 200))}" > /dev/null \
        || echo "record: cannot move the window; recording in place" >&2
}
# shellcheck disable=SC2329 # called by cleanup on the EXIT trap
restore_window() {
    [[ -z $window_position ]] || system_events "set position of window 1 to {$window_position}" > /dev/null || true
}

tmp_files=()
# shellcheck disable=SC2329 # called by the EXIT trap
cleanup() {
    restore_window
    rm -f ${tmp_files[@]+"${tmp_files[@]}"}
}
trap cleanup EXIT

# Start fresh so the recording sees playback, not an ended clip. Quit every copy sharing the bundle ID.
for _ in $(seq 20); do
    pgrep -f "$binary_re" > /dev/null || break
    osascript -e "quit app id \"$bundle_id\"" 2> /dev/null || true
    sleep 0.5
done
pgrep -f "$binary_re" > /dev/null && die "$binary did not quit"
# -n: LaunchServices briefly keeps a quit instance registered and would hand it the file.
open_app -n -a "$app" ${launch_env[@]+"${launch_env[@]}"} "$file" || die "cannot open $app"
for _ in $(seq 20); do pid="$(pgrep -nf "$binary_re" || true)"; [[ -n $pid ]] && break; sleep 0.25; done
[[ -n $pid ]] || die "$binary did not launch"
sleep "$warmup"
[[ "$(pgrep -nf "$binary_re" || true)" == "$pid" ]] || die "$binary (pid $pid) exited during warmup"
if $foreground; then
    # Activate by path: activating by bundle ID can launch another copy (Xcode DerivedData) with no file.
    open_app -a "$app" || die "cannot activate $app"
    park_window
fi

# Opening by path hands the file to the running instance, which replaces its session.
reopener() {
    local interval
    interval="$(awk -v s="$seconds" -v n="$reopen" 'BEGIN { print s / (n + 1) }')"
    for _ in $(seq "$reopen"); do
        sleep "$interval"
        open_app -a "$app" "$file" || echo "record: reopen failed" >&2
    done
}

if $memgraph; then
    snapshot() {
        # --forkCorpse: scan a copy so playback pauses only for the fork. Full mode keeps the history of freed
        # allocations, which malloc_history -highWaterMark and the cumulative counts need.
        local history=()
        [[ $malloc_stacks == full ]] && history=(--fullStackHistory)
        leaks --forkCorpse ${history[@]+"${history[@]}"} --outputGraph="$1" "$pid" > /dev/null 2>&1 \
            || die "leaks --outputGraph failed for pid $pid"
        echo "$1"
    }
    snapshot "$output-start.memgraph"
    reopener &
    sleep "$seconds"
    wait
    snapshot "$output-end.memgraph"
    exit 0
fi
((reopen == 0)) || reopener &

err="$(mktemp)"
json="$(mktemp)"
tmp_files+=("$err" "$json")
high_frequency_re='"highFrequency"[[:space:]]*:[[:space:]]*'
for dir in "${developer_dirs[@]}"; do
    [[ -x $dir/usr/bin/xctrace ]] || continue
    options=()
    if $high_frequency; then
        # --recording-options needs every option of the template, so edit the full set.
        DEVELOPER_DIR="$dir" xcrun xctrace record --template "$template" --instrument os_signpost --show-recording-options \
            | sed -E "s/($high_frequency_re)false/\1true/" > "$json" || die "xctrace --show-recording-options failed"
        grep -Eq "${high_frequency_re}true" "$json" \
            || die "--high-frequency: template '$template' of ${dir%%/Contents/*} has no highFrequency option"
        options=(--recording-options "$json")
    fi
    if DEVELOPER_DIR="$dir" xcrun xctrace record --template "$template" --instrument os_signpost ${options[@]+"${options[@]}"} \
        --attach "$pid" --time-limit "${seconds}s" --no-prompt --output "$output" 2> "$err" >&2 && [[ -e $output ]]; then
        cat "$err" >&2
        # Default TRACE of cpu_profile.py.
        latest="$root/tmp/profile/latest.trace"
        [[ $output -ef $latest ]] || ln -sfn "$output" "$latest"
        echo "$output"
        exit 0
    fi
    cat "$err" >&2
    grep -qE 'Cannot find process|Error connecting to DTServiceHub' "$err" || die "xctrace failed"
    echo "record: xctrace of ${dir%%/Contents/*} cannot attach; trying the next Xcode" >&2
done
die "no Xcode could attach; quit Instruments.app and retry"
