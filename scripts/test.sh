#!/usr/bin/env bash
# Usage: scripts/test.sh [<package dir>...]
# Runs `swift test` in the given packages (default: every tracked package in the repo that has Tests/), plus again
# with `--traits Metrics` where the package declares that trait (#if Metrics tests). Run by prek on pre-push and by CI.
# Needs Vendor/ (scripts/build-ffmpeg.sh, scripts/build-libass.sh, scripts/build-dav1d.sh, scripts/build-glslang.sh,
# scripts/build-libsmb2.sh) and the test clips (scripts/make-fixtures.sh).
# Packages build in parallel, then test in parallel: tests start only after every build so timing tests don't share the CPU with compilers,
# and at most one test process per two CPUs runs at once, each at most four tests per CPU, so on few cores (CI's virtual
# machine) timing tests don't starve.
# Tests run with Metal API and shader validation (`man MetalValidation`); see docs/architecture.md#測試策略.
# A package's test run longer than FLOW_TEST_TIMEOUT seconds (default 600) fails: its processes are sampled to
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

# Tracked manifests only, so SwiftPM checkouts under .build/ are never picked up; not the module templates in SDK/.
if ((${#dirs[@]} == 0)); then
    while IFS= read -r manifest; do
        dir="$(dirname "$manifest")"
        if [[ -d $dir/Tests ]]; then
            dirs+=("$dir")
        fi
    done < <(git ls-files -- '*/Package.swift' ':!:SDK/')
fi

logs="$(mktemp -d)"
trap 'rm -rf "$logs"' EXIT

# `<path>` or `<path>:Metrics`.
packages=()
for dir in "${dirs[@]}"; do
    packages+=("$dir")
    if grep -q 'name: "Metrics"' "$dir/Package.swift"; then
        packages+=("$dir:Metrics")
    fi
done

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
    local pid="$1" limit="$2" package="$3" start=$SECONDS tree=() samplers=() name process
    while kill -0 "$pid" 2>/dev/null; do
        if ((SECONDS - start >= limit)); then
            while IFS= read -r process; do tree+=("$process"); done < <(process_tree "$pid")
            mkdir -p "$samples"
            name="${package//[\/:]/-}"
            for process in "${tree[@]}"; do
                sample "$process" 5 -file "$samples/$name.$process.txt" >/dev/null 2>&1 &
                samplers+=($!)
            done
            wait "${samplers[@]}" || true
            kill -KILL "${tree[@]}" 2>/dev/null || true
            echo "test: $package timed out after ${limit}s (FLOW_TEST_TIMEOUT); samples in $samples/$name.*.txt"
            return 124
        fi
        sleep 1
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

# Runs `$@ --package-path <path>` for every entry in `packages`, at most `--jobs` at once and each within `--timeout`
# seconds if given; failed ones move to `failed`.
run() {
    local limit="" max_jobs=""
    while [[ $1 == --timeout || $1 == --jobs ]]; do
        if [[ $1 == --timeout ]]; then limit="$2"; else max_jobs="$2"; fi
        shift 2
    done
    local phase="$1"
    shift
    local pids=() passed=() package path traits i
    for i in "${!packages[@]}"; do
        if [[ -n $max_jobs ]]; then
            while (($(running ${pids[@]+"${pids[@]}"}) >= max_jobs)); do sleep 0.2; done
        fi
        package="${packages[$i]}"
        path="${package%:Metrics}"
        traits=()
        # Own scratch path: sharing .build with the default traits would rebuild both every run.
        [[ $package == *:Metrics ]] && traits=(--traits Metrics --scratch-path "$path/.build/metrics")
        (
            start=$SECONDS
            if [[ -n $limit ]]; then
                "$@" --package-path "$path" ${traits[@]+"${traits[@]}"} >"$logs/$i.log" 2>&1 &
                wait_within $! "$limit" "$package" >>"$logs/$i.log" 2>&1
            else
                "$@" --package-path "$path" ${traits[@]+"${traits[@]}"} >"$logs/$i.log" 2>&1
            fi
            echo "$((SECONDS - start))" >"$logs/$i.time"
        ) &
        pids+=($!)
    done
    for i in "${!packages[@]}"; do
        package="${packages[$i]}"
        if wait "${pids[$i]}"; then
            echo "$phase: $package passed ($(cat "$logs/$i.time")s)"
            passed+=("$package")
        else
            cat "$logs/$i.log" >&2
            echo "$phase: $package failed" >&2
            failed+=("$package")
        fi
    done
    packages=(${passed[@]+"${passed[@]}"})
}

run build swift build --build-tests

# Only in tests, so shipped code never pays for validation. A shader fault only logs and zero-fills, so abort to fail the run;
# stderr puts the report in the log printed on failure.
export MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 MTL_SHADER_VALIDATION_ABORT_ON_FAULT=1 MTL_SHADER_VALIDATION_REPORT_TO_STDERR=1
cpus=$(sysctl -n hw.ncpu)
# Swift Testing otherwise starts every test of a process at once; on few cores the scheduling delays reach 50 ms and more,
# past timing tests' tolerances. Experimental Swift Testing variable; a value already set is kept.
export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH="${SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH:-$((cpus * 4))}"
test_jobs=$((cpus / 2))
((${#packages[@]} > 0)) && run --timeout "$test_timeout" --jobs "$((test_jobs > 1 ? test_jobs : 1))" test swift test --skip-build --disable-xctest

if ((${#failed[@]} > 0)); then
    echo "test: failed in ${failed[*]}" >&2
    exit 1
fi
