#!/usr/bin/env bash
# Usage: scripts/test.sh [<package dir>...]
# Runs the tests of the given packages (default: every tracked package in the repo that has Tests/), plus again with the
# `Metrics` trait where the package declares it (#if Metrics tests). Run by prek on pre-push and by CI.
# Needs Vendor/ (scripts/build-ffmpeg.sh, scripts/build-libass.sh, scripts/build-dav1d.sh, scripts/build-glslang.sh,
# scripts/build-libsmb2.sh) and the test clips (scripts/make-fixtures.sh).
# All packages build together, once without and once with `Metrics`, into .build/tests/: apart, each of them would compile
# Core again. Given packages build each into its own .build, as `swift test --package-path` does.
# Every test target runs in a process of its own. Tests start only after every build so timing tests don't share the CPU
# with compilers, and at most one test process per three CPUs runs at once, each with at most one test per CPU, so timing
# tests don't starve: with one per two CPUs, some failed in about half the runs on 16 cores.
# Tests run with Metal API and shader validation (`man MetalValidation`); see docs/architecture.md#testing.
# A test target that runs longer than FLOW_TEST_TIMEOUT seconds (default 600) fails: its processes are sampled to
# tmp/test-timeout/ for diagnosis, then killed.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"

# Resolved before `cd` so paths relative to the caller's directory work.
dirs=()
for arg in "$@"; do
    if [[ ! -d $arg/Tests ]]; then
        echo "test: $arg has no Tests/" >&2
        exit 2
    fi
    dir="$(cd "$arg" && pwd)"
    dirs+=("${dir#"$root"/}")
done

cd "$root"

logs="$(mktemp -d)"
trap 'rm -rf "$logs"' EXIT

declares_metrics() { grep -q 'name: "Metrics"' "$1/Package.swift"; }

# One `swift build` each, and the test runs from it: a label, the packages whose tests it has, and SwiftPM's options.
# Options hold no spaces of their own: paths are relative to the root.
builds=()
build_dirs=()
build_options=()
add_build() {
    builds+=("$1")
    build_dirs+=("$2")
    build_options+=("$3")
}

# Writes the workspace `$1` with the packages `$2...` for `--multiroot-data-file`, which builds them as one.
write_workspace() {
    local workspace="$1" dir
    shift
    mkdir -p "$workspace/xcshareddata/swiftpm"
    {
        echo '<?xml version="1.0" encoding="UTF-8"?>'
        echo '<Workspace version="1.0">'
        for dir in "$@"; do echo "<FileRef location=\"absolute:$root/$dir\"></FileRef>"; done
        echo '</Workspace>'
    } >"$workspace/contents.xcworkspacedata"
    # Where SwiftPM reads a workspace's pins; only Benchmarks has remote dependencies.
    cp Benchmarks/Package.resolved "$workspace/xcshareddata/swiftpm/Package.resolved"
}

shared=.build/tests
if ((${#dirs[@]} == 0)); then
    plain=()
    # Benchmarks turns `Metrics` on in the packages it depends on, for the whole build: it goes with their Metrics tests,
    # and `--traits`, which it does not declare, is not needed.
    metrics=(Benchmarks)
    # Tracked manifests only, so SwiftPM checkouts under .build/ are never picked up; not the module templates in SDK/.
    while IFS= read -r manifest; do
        dir="$(dirname "$manifest")"
        [[ -d $dir/Tests && $dir != Benchmarks ]] || continue
        plain+=("$dir")
        if declares_metrics "$dir"; then
            if ! grep -qF "path: \"../$dir\", traits: [\"Metrics\"]" Benchmarks/Package.swift; then
                echo "test: $dir declares Metrics, but Benchmarks/Package.swift does not turn it on" >&2
                exit 2
            fi
            metrics+=("$dir")
        fi
    done < <(git ls-files -- '*/Package.swift' ':!:SDK/')
    write_workspace "$shared/plain.xcworkspace" "${plain[@]}"
    write_workspace "$shared/metrics.xcworkspace" "${metrics[@]}"
    add_build "all packages" "${plain[*]}" "--multiroot-data-file $shared/plain.xcworkspace --scratch-path $shared/plain"
    add_build "all packages:Metrics" "${metrics[*]}" "--multiroot-data-file $shared/metrics.xcworkspace --scratch-path $shared/metrics"
else
    for dir in "${dirs[@]}"; do
        add_build "$dir" "$dir" "--package-path $dir"
        if declares_metrics "$dir"; then
            # Own scratch path: sharing .build with the default traits would rebuild both every run.
            add_build "$dir:Metrics" "$dir" "--package-path $dir --traits Metrics --scratch-path $dir/.build/metrics"
        fi
    done
fi

failed=()
test_timeout="${FLOW_TEST_TIMEOUT:-600}"
if [[ ! $test_timeout =~ ^[1-9][0-9]*$ ]]; then
    echo "test: FLOW_TEST_TIMEOUT must be whole seconds" >&2
    exit 2
fi
samples="$root/tmp/test-timeout"

# `$1` and its descendants, parents first.
process_tree() {
    local child
    echo "$1"
    for child in $(pgrep -P "$1"); do
        process_tree "$child"
    done
}

# Waits for `$1`, the run of `$3`; past `$2` seconds, samples and kills its process tree and fails.
wait_within() {
    local pid="$1" limit="$2" label="$3" start=$SECONDS tree=() samplers=() name process
    while kill -0 "$pid" 2>/dev/null; do
        if ((SECONDS - start >= limit)); then
            while IFS= read -r process; do tree+=("$process"); done < <(process_tree "$pid")
            mkdir -p "$samples"
            name="${label//[\/:]/-}"
            for process in "${tree[@]}"; do
                sample "$process" 5 -file "$samples/$name.$process.txt" >/dev/null 2>&1 &
                samplers+=($!)
            done
            wait "${samplers[@]}" || true
            kill -KILL "${tree[@]}" 2>/dev/null || true
            echo "test: $label timed out after ${limit}s (FLOW_TEST_TIMEOUT); samples in $samples/$name.*.txt"
            return 124
        fi
        sleep 0.1
    done
    wait "$pid"
}

# Number of `$@` that are still running.
running() {
    local count=0 pid
    for pid in "$@"; do
        if kill -0 "$pid" 2>/dev/null; then count=$((count + 1)); fi
    done
    echo "$count"
}

# Builds all of `builds` at once; exits if one fails.
build_all() {
    local pids=() options i
    for i in "${!builds[@]}"; do
        read -ra options <<<"${build_options[$i]}"
        (
            start=$SECONDS
            swift build --build-tests "${options[@]}" >"$logs/build.$i.log" 2>&1
            echo "$((SECONDS - start))" >"$logs/build.$i.time"
        ) &
        pids+=($!)
    done
    for i in "${!builds[@]}"; do
        if wait "${pids[$i]}"; then
            echo "build: ${builds[$i]} passed ($(cat "$logs/build.$i.time")s)"
        else
            cat "$logs/build.$i.log" >&2
            failed+=("${builds[$i]}")
        fi
    done
    if ((${#failed[@]} > 0)); then
        echo "test: failed to build ${failed[*]}" >&2
        exit 1
    fi
}

# Prints `<seconds>|<build index>|<label>|<test target>` for every test target, the longest in the last run first, so none of
# them starts last; new ones count as long.
list_tests() {
    local i dir name label
    for dir in $(printf '%s\n' "${build_dirs[@]}" | tr ' ' '\n' | sort -u); do
        swift package --package-path "$dir" dump-package >"$logs/manifest.${dir//\//-}.json" &
    done
    wait
    for i in "${!builds[@]}"; do
        for dir in ${build_dirs[$i]}; do
            /usr/bin/jq -r '.targets[] | select(.type == "test") | .name' "$logs/manifest.${dir//\//-}.json" >"$logs/names"
            if [[ ! -s $logs/names ]]; then
                echo "test: no test targets in $dir" >&2
                return 1
            fi
            while IFS= read -r name; do
                label="$dir/$name"
                [[ ${builds[$i]} == *:Metrics ]] && label+=":Metrics"
                echo "$(awk -v label="$label" '$2 == label { time = $1 } END { print (time == "" ? 9999 : time) }' "$times")|$i|$label|$name"
            done <"$logs/names"
        done
    done | sort -t '|' -k1,1rn -s
}

# Runs every test target of `builds`, at most `$1` at once.
test_all() {
    local max_jobs="$1" pids=() labels=() options build label name i=0
    while IFS='|' read -r _ build label name; do
        while (($(running ${pids[@]+"${pids[@]}"}) >= max_jobs)); do sleep 0.1; done
        read -ra options <<<"${build_options[$build]}"
        (
            start=$SECONDS
            swift test --skip-build --disable-xctest "${options[@]}" --test-product "$name" >"$logs/$i.log" 2>&1 &
            wait_within $! "$test_timeout" "$label" >>"$logs/$i.log" 2>&1
            echo "$((SECONDS - start))" >"$logs/$i.time"
        ) &
        pids+=($!)
        labels+=("$label")
        i=$((i + 1))
    done <"$logs/tests"
    for i in "${!labels[@]}"; do
        label="${labels[$i]}"
        if wait "${pids[$i]}"; then
            echo "test: $label passed ($(cat "$logs/$i.time")s)"
            echo "$(cat "$logs/$i.time") $label" >>"$logs/times"
        else
            cat "$logs/$i.log" >&2
            echo "test: $label failed" >&2
            failed+=("$label")
        fi
    done
    # Of targets not run now or failed, the times known stay.
    if [[ -s $logs/times ]]; then
        awk '!seen[$2]++' "$logs/times" "$times" >"$logs/merged"
        cp "$logs/merged" "$times"
    fi
}

mkdir -p "$shared"
times="$shared/times"
touch "$times"

build_all
list_tests >"$logs/tests"

# Only in tests, so shipped code never pays for validation. A shader fault only logs and zero-fills, so abort to fail the run;
# stderr puts the report in the log printed on failure.
export MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 MTL_SHADER_VALIDATION_ABORT_ON_FAULT=1 MTL_SHADER_VALIDATION_REPORT_TO_STDERR=1
cpus=$(sysctl -n hw.ncpu)
# Swift Testing otherwise starts every test of a process at once; on few cores the scheduling delays reach 50 ms and more,
# past timing tests' tolerances. Experimental Swift Testing variable; a value already set is kept.
export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH="${SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH:-$cpus}"
test_jobs=$((cpus / 3))
test_all "$((test_jobs > 1 ? test_jobs : 1))"

if ((${#failed[@]} > 0)); then
    echo "test: failed in ${failed[*]}" >&2
    exit 1
fi
