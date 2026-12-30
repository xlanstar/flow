#!/usr/bin/env bash
# Benchmark entry point (docs/benchmark.md#categories).
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: scripts/bench.sh [command] [args...]

Gate:
  (none)               size, then micro even if size fails; exits with the worse result
  size                 FlowMac Release archive: sizes, dylib count, licenses; against the baseline only
  micro [filter]       Hot-path micro benchmarks; against Thresholds/ and the baseline
  playback [filter]    Playback scenarios; against Thresholds/ (budgets) and the baseline; a regression fails only
                       if a rerun of the regressed scenarios regresses too
  launch [filter]      Flow.app on screen to its first frame, cold (sudo purge) and warm; against Thresholds/ only

Report:
  compete [filter]     Flow.app against IINA, mpv, VLC and QuickTime Player on screen (docs/compete.md)
  compare [--against FILE] [target]
                       Markdown diff of the last run against the latest History/ record, or FILE; does not measure
  last-run             The last run of every target as one History/ record on stdout, for compare --against
  list [target]        Benchmark names that filters match; target is micro, playback, launch, or compete

Record (appends to Benchmarks/History/; commit it on its own):
  baseline [--fresh] [--allow-dirty]
                       size, micro and playback as the local baseline, without gating. Reuses a passing full last
                       run on this commit and toolchain unless --fresh; refuses uncommitted changes (Markdown aside)
                       unless --allow-dirty
  launch --record      Every launch scenario, even over budget, to History/Launch/
  compete --record     Every compete scenario to History/Compete/ and docs/compete.md

Arguments:
  filter   Regex matching a whole benchmark name (see list), e.g. 'play-1080p24.*', warm, 'flow-.*'; default all;
           not with --record
  target   For compare: size, micro, or playback; default every target with a last run

The local baseline gates only while it is the latest record in History/<BENCH_BASELINE>.jsonl; otherwise size only
reports, and micro and playback check Thresholds/ only.

Requirements (every target but size):
  all                         AC power, Low Power Mode off, not demoted by taskpolicy or launchd, nominal
                              thermal state (fails at once, without waiting to cool down)
  playback, launch, compete   Built-in audio output
  launch, compete             Display awake and unlocked; Flow and the compared players quit
  compete                     Accessibility (window placement), Automation (QuickTime Player); --record needs bun

Isolation:
  Benchmarks run with only the FLOW_BENCH_* variables below and DEVELOPER_DIR from the shell, and an empty home,
  Benchmarks/.build/home, made anew for each measurement; the apps they open inherit both, so no settings, playback
  history, modules or caches of this machine are read. Flow's user defaults are set aside while launch and compete run, and restored afterwards (or
  by the next launch or compete if the run was killed).

Environment:
  BENCH_BASELINE             Name of the baseline and of its History/ files (default: chip, e.g. m4-max, m1)
  FLOW_BENCH_APP             Flow.app for launch and compete; skips building build/release/Flow.app
  FLOW_BENCH_APP_ARGUMENTS   Extra launch arguments (user defaults) for Flow.app in launch and compete, for an A/B;
                             not with --record

Exit status: 0 passed; 2 regression; 3 a benchmark did not finish (an unmet requirement or a crash); 64 usage;
other values are build or tool failures.

Design and gates: docs/benchmark.md
USAGE
}

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

chip="$(sysctl -n machdep.cpu.brand_string | sed -E 's/^Apple //' | tr '[:upper:] ' '[:lower:]-')"
# Names this machine's baseline and History/ files.
machine="${BENCH_BASELINE:-$chip}"
# Local, git-ignored baseline holding the latest run; checks and `compare` read it instead of measuring again.
last_run=last-run
# Targets in the baseline and History/.
baseline_targets=(Micro Size Playback)
size_report="$root/Benchmarks/.build/size-report.json"
history_dir="$root/Benchmarks/History"
compete_dir="$history_dir/Compete"
launch_dir="$history_dir/Launch"
# jq programs, kept apart so they can be run on fixtures.
jq_dir="$root/scripts/bench"
# The clean environment's home and PATH (`clean`).
bench_home="$root/Benchmarks/.build/home"
bench_path=/usr/bin:/bin:/usr/sbin:/sbin
# Flow's user defaults live in cfprefsd, which ignores the clean home, so `set_aside_defaults` moves them here.
flow_defaults=dev.lanstar.flow
defaults_backup="$root/Benchmarks/.build/$flow_defaults.plist"

# `swift package benchmark` turns BenchmarkTool's failure statuses, which the gate needs, into 1, and plans the whole
# package on every call (about 3 s or more; `micro` makes over 15). So build once with SwiftPM and run
# package-benchmark's BenchmarkTool directly. Its arguments are the plugin's private interface: on upgrading, compare
# `bench` with `swift package benchmark ... --debug`.
benchmark_version=1.47.1
# Processes per Micro benchmark (docs/benchmark.md#baseline-and-gates); odd, so the median is one of them.
micro_runs=5
main_bin=
playback_bin=

# Exit codes. BenchmarkTool exits 2 (regression) also when a benchmark fails to run while measuring, so `measure`
# turns that into `incomplete`.
regression=2
incomplete=3
usage_code=64

# --- Arguments

usage_error() {
    echo "bench: $1; see \`scripts/bench.sh --help\`" >&2
    exit "$usage_code"
}

# no_arguments <command> [args...]
no_arguments() {
    local command=$1
    shift
    [[ $# -eq 0 ]] || usage_error "$command takes no arguments: $*"
}

# filter_of <command> [filter]: sets the caller's `filter`; `.*` selects every benchmark.
filter_of() {
    local command=$1
    shift
    [[ $# -le 1 ]] || usage_error "$command takes at most one filter: $*"
    [[ ${1:-} != -* ]] || usage_error "unknown $command option '$1'"
    filter=${1:-.*}
}

# record_or_filter <command> [--record | filter]: sets the caller's `record` and `filter`.
record_or_filter() {
    local command=$1
    shift
    if [[ ${1:-} != --record ]]; then
        filter_of "$command" "$@"
        return
    fi
    [[ $# -eq 1 ]] || usage_error "$command --record runs every scenario; no filter"
    [[ -z ${FLOW_BENCH_APP_ARGUMENTS:-} ]] \
        || usage_error "$command --record measures Flow as shipped; unset FLOW_BENCH_APP_ARGUMENTS"
    record=1
}

# --- Clean environment (docs/benchmark.md#baseline-and-gates)

# clean <command...>: <command> with only the variables benchmarks need and the clean home. Apps opened through
# LaunchServices inherit the caller's environment, so Flow.app and the compared players read no settings or caches from
# the user's home, and no variable from the user's shell (e.g. MTL_HUD_ENABLED).
clean() {
    local variable environment=(
        HOME="$bench_home" CFFIXED_USER_HOME="$bench_home" PATH="$bench_path"
        TMPDIR="${TMPDIR:-$(getconf DARWIN_USER_TEMP_DIR)}" USER="${USER:-$(id -un)}" LOGNAME="${LOGNAME:-$(id -un)}"
    )
    for variable in DEVELOPER_DIR FLOW_BENCH_APP FLOW_BENCH_APP_ARGUMENTS FLOW_BENCH_GATE FLOW_SIZE_REPORT; do
        [[ -z ${!variable:-} ]] || environment+=("$variable=${!variable}")
    done
    mkdir -p "$bench_home"
    env -i "${environment[@]}" "$@"
}

# Moves Flow's user defaults (window frames, control bar, MCP server, language) aside until `restore_defaults`; first
# restores those a killed run left aside.
set_aside_defaults() {
    if [[ -f $defaults_backup ]]; then
        echo "bench: restoring the $flow_defaults defaults an interrupted run set aside" >&2
        restore_defaults
    fi
    mkdir -p "$(dirname "$defaults_backup")"
    # Through a partial file, so a killed export never replaces the user's defaults with a truncated copy.
    defaults export "$flow_defaults" "$defaults_backup.partial"
    mv "$defaults_backup.partial" "$defaults_backup"
    defaults delete "$flow_defaults" 2> /dev/null || true
}

restore_defaults() {
    [[ -f $defaults_backup ]] || return 0
    defaults delete "$flow_defaults" 2> /dev/null || true
    defaults import "$flow_defaults" "$defaults_backup"
    rm -f "$defaults_backup"
}

# --- Build and run BenchmarkTool

# BenchmarkTool depends only on package-benchmark and the toolchain; a stamp skips SwiftPM's no-op planning (~5 s).
build_tool() {
    local scratch=$1 bin=$2 stamp="$1/benchmark-tool.stamp" key
    key="$benchmark_version $(swift --version 2>&1 | head -1)"
    [[ -x "$bin/BenchmarkTool" && "$(cat "$stamp" 2> /dev/null)" == "$key" ]] && return
    swift build --package-path Benchmarks -c release --scratch-path "$scratch" --product BenchmarkTool >&2 || return
    echo "$key" > "$stamp"
}

# build_products <scratch> [product...]: prints the bin path. Without a product, builds every target in one SwiftPM run,
# since each run plans the whole package graph (~5 s) even when nothing changed.
# Errors return explicitly: command substitution does not inherit `set -e`.
build_products() {
    local scratch="$root/Benchmarks/$1" product bin
    shift
    bin="$(swift build --package-path Benchmarks -c release --scratch-path "$scratch" --show-bin-path)" || return
    build_tool "$scratch" "$bin" || return
    if [[ $# -eq 0 ]]; then
        swift build --package-path Benchmarks -c release --scratch-path "$scratch" >&2 || return
    fi
    for product in "$@"; do
        swift build --package-path Benchmarks -c release --scratch-path "$scratch" --product "$product" >&2 || return
    done
    echo "$bin"
}

# Playback builds without malloc-interposer in its own scratch path: the interposer's size header breaks frees inside
# AVAudioEngine teardown and deadlocks on Foundation thread exit; Micro keeps it for `mallocCountTotal`.
# Without the interposer SwiftPM drops its pin from Package.resolved, so restore the file afterwards.
build_playback() {
    local resolved code=0
    resolved="$(mktemp)"
    cp Benchmarks/Package.resolved "$resolved"
    BENCHMARK_DISABLE_MALLOC_INTERPOSER=1 build_products .build/playback Playback PlaybackWorker || code=$?
    cp "$resolved" Benchmarks/Package.resolved
    rm -f "$resolved"
    return "$code"
}

# prepare <target>...: builds once per scratch path. Call outside pipelines so the bin paths persist.
prepare() {
    local pinned target
    pinned="$(jq -r '.pins[] | select(.identity == "benchmark") | .state.version' Benchmarks/Package.resolved)"
    if [[ $pinned != "$benchmark_version" ]]; then
        echo "bench: package-benchmark $pinned, expected $benchmark_version; recheck BenchmarkTool arguments" >&2
        exit 1
    fi
    for target in "$@"; do
        if [[ $target == Playback ]]; then
            [[ -n $playback_bin ]] || playback_bin="$(build_playback)"
        else
            [[ -n $main_bin ]] || main_bin="$(build_products .build)"
        fi
    done
}

# bench [--format <format>] <target> <BenchmarkTool arguments...>; text by default. Unlike the plugin, also passes the
# executable to compare two baselines, so the thresholds are the code's rather than those recorded in the baseline.
bench() {
    local format=text
    [[ $1 != --format ]] || { format=$2; shift 2; }
    local target=$1 bin=$main_bin
    shift
    [[ $target != Playback ]] || bin=$playback_bin
    [[ -n $bin ]] || { echo "bench: $target not prepared" >&2; exit 1; }
    (cd Benchmarks && clean "$bin/BenchmarkTool" --baseline-storage-path "$root/Benchmarks/" --format "$format" \
        --grouping benchmark --benchmark-package-identifier benchmark --no-progress \
        --targets "$target" --benchmark-executable-paths "$bin/$target" "$@")
}

# names <target>: its benchmark names, one per line.
names() {
    bench "$1" --command list | awk '/^Target .* available benchmarks:$/ { listing = 1; next } /^$/ { listing = 0 } listing'
}

# matching <target> <filter>: the names <filter> selects. BenchmarkTool matches whole names, and fails a check that
# selects nothing as a regression, so an empty selection is a usage error here. Perl's regex syntax stands in for
# Swift's; they agree on the common subset.
matching() {
    local all selected
    all="$(names "$1")" || return
    selected="$(FILTER=$2 perl -nle 'print if /\A(?:$ENV{FILTER})\z/' <<< "$all")" || usage_error "invalid filter '$2'"
    if [[ -z $selected ]]; then
        echo "bench: no $1 benchmark is named '$2' (filters match whole names); names:"$'\n'"  ${all//$'\n'/$'\n'  }" >&2
        exit "$usage_code"
    fi
    echo "$selected"
}

# --- Gate

# run_each <command>...: every command, even after one fails; each in a subshell so its `exit` or `set -e` ends only
# it. Returns the worst code: another failure over a regression over a pass.
run_each() {
    local result=0 code command
    for command in "$@"; do
        set +e
        (
            set -e
            "$command"
        )
        code=$?
        set -e
        [[ $code -eq 0 ]] || echo "bench: $command exited $code" >&2
        if [[ $result -eq 0 || ($result -eq $regression && $code -ne 0) ]]; then result=$code; fi
    done
    return "$result"
}

# gate [--budget] <command>...: BenchmarkTool exits 2 on a regression and 4 when only improvements exceed thresholds,
# which passes.
gate() {
    local budget='' code=0
    [[ $1 != --budget ]] || { budget=1; shift; }
    "$@" 2>&1 || code=$?
    if [[ $code -eq 4 ]]; then
        # Under a budget is the normal case, not a reason to update.
        [[ -n $budget ]] || echo "bench: better than thresholds; consider updating them or the baseline" >&2
        return 0
    fi
    return "$code"
}

# has_baseline <target> <action>: the local baseline exists and is the latest History/ record, so the gate never uses
# numbers History/ lacks, e.g. after pulling a record made elsewhere. Otherwise prints why and <action>.
has_baseline() {
    local dir="Benchmarks/.benchmarkBaselines/$1/$machine" latest
    if [[ ! -f $dir/results.json ]]; then
        echo "bench: no $1 baseline '$machine'; $2" >&2
        return 1
    fi
    latest="$(jq -sr 'max_by(.date).date' "$history_dir/$machine.jsonl" 2> /dev/null)" || latest=
    if [[ -z $latest || "$(jq -r .date "$dir/environment.json" 2> /dev/null)" != "$latest" ]]; then
        echo "bench: $1 baseline '$machine' is not the latest History/ record; $2; run \`scripts/bench.sh baseline\`" >&2
        return 1
    fi
}

# Environment fields that one record shares: the commit, machine, and toolchain.
same_run='{commit, chip, model, macOS, xcode, swift}'

# mark_reusable <target> <filter>: after `last-run` passed its gate, lets `baseline` record it instead of measuring
# again, if it covers every benchmark. `measure` removes the mark.
mark_reusable() {
    local dir="Benchmarks/.benchmarkBaselines/$1/$last_run"
    [[ $2 == '.*' ]] || return 0
    jq -c "$same_run + {dirty}" "$dir/summary.json" > "$dir/reusable.json"
}

# reusable <target> <environment>: `last-run` is marked and was made on <environment>'s commit and toolchain, both clean.
reusable() {
    local file="Benchmarks/.benchmarkBaselines/$1/$last_run/reusable.json"
    [[ -f $file ]] && jq -e --argjson now "$2" ". == (\$now | $same_run + {dirty}) and (.dirty | not)" "$file" > /dev/null
}

# measure <target> <filter> [name]: one run, saved as <name> (default `last-run`) with a History-format summary.json
# for `compare`. Returns `incomplete` if a benchmark did not finish.
measure() {
    local name=${3:-$last_run}
    local dir="Benchmarks/.benchmarkBaselines/$1/$name"
    rm -rf "$dir"
    if ! record "$1" "$name" "$2"; then
        echo "bench: $1 did not finish; see above" >&2
        return "$incomplete"
    fi
    summarize "$name" "$(environment "$(dirty)")" "$1" > "$dir/summary.json"
}

# process_runs <target> <name>: the stored baselines of each process, for the checks that hold in all of them.
process_runs() {
    if [[ $1 == Micro ]]; then
        seq -f "$2-%g" "$micro_runs"
    else
        echo "$2"
    fi
}

# record <target> <name> <filter>: measures into <name>. Micro varies more between processes than between samples in
# one, so it measures every benchmark in `micro_runs` processes, interleaved across benchmarks, and keeps for each
# benchmark the process with the median instruction count p50; each process stays as <name>-<n>.
# Errors return explicitly: callers test the result, which disables `set -e`.
record() {
    local target=$1 name=$2 filter=$3 dir="Benchmarks/.benchmarkBaselines/$1" run runs=()
    # Nothing an earlier measurement left in the home, e.g. playback history, carries over.
    rm -rf "$bench_home"
    if [[ $target != Micro ]]; then
        bench "$target" --command baseline --baseline-operation update --baseline "$name" --filter "$filter"
        return
    fi
    for run in $(process_runs Micro "$name"); do
        rm -rf "${dir:?}/$run"
        bench Micro --command baseline --baseline-operation update --baseline "$run" --filter "$filter" || return
        summarize "$run" '{}' Micro > "$dir/$run/summary.json" || return
        runs+=("$dir/$run")
    done
    mkdir -p "$dir/$name"
    jq -n --arg name "$name" \
        --slurpfile summaries <(for run in "${runs[@]}"; do cat "$run/summary.json"; done) \
        --slurpfile results <(for run in "${runs[@]}"; do cat "$run/results.json"; done) \
        -f "$jq_dir/median-process.jq" > "$dir/$name/results.json"
}

# check <target> <filter> [name]: <name> (default `last-run`) against Thresholds/, then the baseline if present. Exit 2
# if either regresses; other failures win. For Playback, Thresholds/ holds budgets: FLOW_BENCH_GATE=budget compares p90
# exactly.
check() {
    local target=$1 filter=$2 name=${3:-$last_run} result=0 code=0 budget='' run
    [[ $target != Playback ]] || budget=1
    # Thresholds/ holds deterministic values and budgets, so every Micro process must meet them.
    for run in $(process_runs "$target" "$name"); do
        code=0
        FLOW_BENCH_GATE="${budget:+budget}" gate ${budget:+--budget} bench "$target" --command thresholds \
            --thresholds-operation check --baseline "$run" --filter "$filter" || code=$?
        case $code in 0) ;; "$regression") result=$regression ;; *) return "$code" ;; esac
    done
    has_baseline "$target" "skipped relative check" || return "$result"
    code=0
    gate ${budget:+--budget} bench "$target" --command baseline --baseline-operation check --baseline "$machine" \
        --baseline "$name" --filter "$filter" || code=$?
    case $code in 0) ;; "$regression") result=$regression ;; *) return "$code" ;; esac
    return "$result"
}

# regressed_filter <target> <log>: regressed names from BenchmarkTool's deviation headers, as a whole-match regex.
regressed_filter() {
    sed -nE "s/^(Deviations worse than threshold|Threshold deviations) for $1:(.+)\$/\\2/p" "$2" \
        | sort -u | sed 's/[][\.*^$+?(){}|]/\\&/g' | paste -sd '|' - | sed -E 's/^(.+)$/(\1)/'
}

# --- Commands

# The shipped product (docs/benchmark.md#binary-size): a Release archive of FlowMac, stripped and ad hoc signed, with its link map.
size_report() {
    local derived="$root/Benchmarks/.build/xcode" archive="$root/Benchmarks/.build/size/FlowMac.xcarchive" map
    scripts/generate-project.sh >&2
    rm -rf "$archive"
    # ARCHS=arm64 keeps package targets from also building x86_64; the app is arm64 only. Same settings as
    # scripts/build.sh.
    xcodebuild archive -project Flow.xcodeproj -scheme FlowMac -destination 'generic/platform=macOS' \
        -skipPackagePluginValidation -derivedDataPath "$derived" -archivePath "$archive" \
        ARCHS=arm64 KEEP_PRIVATE_EXTERNS=YES LD_GENERATE_MAP_FILE=YES -quiet >&2
    map="$derived/Build/Intermediates.noindex/ArchiveIntermediates/FlowMac/IntermediateBuildFilesPath/Flow.build/Release/FlowMac.build/Flow-LinkMap-normal-arm64.txt"
    [[ -f "$map" ]] || { echo "bench: link map not found: $map" >&2; exit 1; }
    scripts/check-licenses.sh "$archive/Products/Applications/Flow.app"
    scripts/check-link-order.sh "$map"
    mkdir -p "$(dirname "$size_report")"
    scripts/bench-size.sh "$archive/Products/Applications/Flow.app" --link-map "$map" > "$size_report"
    echo "bench: size report at ${size_report#"$root"/}" >&2
}

# Size has no Thresholds/: its deterministic limits are relative to the baseline (Benchmarks/Size/Benchmarks.swift).
size() {
    size_report
    prepare Size
    FLOW_SIZE_REPORT="$size_report" measure Size '.*'
    if has_baseline Size "reporting only"; then
        FLOW_SIZE_REPORT="$size_report" gate bench Size --command baseline --baseline-operation check \
            --baseline "$machine" --baseline "$last_run"
    else
        bench Size --command baseline --baseline-operation read --baseline "$last_run"
    fi
    mark_reusable Size '.*'
}

micro() {
    local filter
    filter_of micro "$@"
    prepare Micro
    matching Micro "$filter" > /dev/null
    measure Micro "$filter"
    check Micro "$filter"
    mark_reusable Micro "$filter"
}

# A regression fails only if a rerun of the regressed scenarios also regresses (docs/benchmark.md#baseline-and-gates).
playback() {
    local filter code rerun log
    filter_of playback "$@"
    prepare Playback
    matching Playback "$filter" > /dev/null
    scripts/make-fixtures.sh --bench >&2
    measure Playback "$filter"
    # The log holds the regressed names.
    log="$(mktemp)"
    set +e
    check Playback "$filter" | tee "$log"
    code=${PIPESTATUS[0]}
    set -e
    # A run that needed a rerun holds the noisy numbers.
    [[ $code -ne 0 ]] || mark_reusable Playback "$filter"
    rerun="$(regressed_filter Playback "$log")"
    rm -f "$log"
    if [[ $code -eq $regression && -n $rerun ]]; then
        echo "bench: regression; rerunning $rerun once" >&2
        code=0
        # Keeps `last-run` whole for `compare`.
        measure Playback "$rerun" last-rerun
        check Playback "$rerun" last-rerun || code=$?
    fi
    return "$code"
}

# Flow.app launched on screen until its first frame (PERF-02), against the budgets in Thresholds/ only: on screen, so
# not in the baseline. `cold` purges the file cache with sudo before every launch. `--record` runs every scenario and
# appends one record to History/Launch/ (docs/benchmark.md#pause-first-frame-and-pacing).
launch() {
    local filter='.*' record='' dirty='' selected keepalive='' code=0
    record_or_filter launch "$@"
    # Before building, which may touch tracked files.
    [[ -z $record ]] || dirty="$(dirty)"
    prepare Launch
    selected="$(matching Launch "$filter")" || exit
    [[ -n ${FLOW_BENCH_APP:-} ]] || scripts/build.sh >&2
    scripts/make-fixtures.sh --bench >&2
    set_aside_defaults
    trap restore_defaults EXIT
    if grep -qx cold <<< "$selected"; then
        sudo -v
        # Keeps the sudo timestamp for `sudo -n purge` while settling and launching.
        while sudo -n -v 2> /dev/null; do sleep 60; done &
        keepalive=$!
        trap 'kill "$keepalive" 2> /dev/null || true; restore_defaults' EXIT
    fi
    measure Launch "$filter" || code=$?
    if [[ $code -eq 0 ]]; then
        bench Launch --command baseline --baseline-operation read --baseline "$last_run"
        gate --budget bench Launch --command thresholds --thresholds-operation check \
            --baseline "$last_run" --filter "$filter" || code=$?
    fi
    if [[ -n $keepalive ]]; then
        kill "$keepalive" 2> /dev/null || true
    fi
    restore_defaults
    trap - EXIT
    # Over budget is still recorded: History/ shows regressions too.
    if [[ -n $record && ($code -eq 0 || $code -eq $regression) ]]; then
        local environment
        environment="$(environment "$dirty" | jq -c --arg display "$(main_display)" '. + {display: $display}')"
        mkdir -p "$launch_dir"
        summarize "$last_run" "$environment" Launch >> "$launch_dir/$machine.jsonl"
        echo "bench: recorded ${launch_dir#"$root"/}/$machine.jsonl; commit it separately" >&2
    fi
    return "$code"
}

# On screen, so the display must be awake and unlocked; each player's window is placed at the same frame.
# `--record` runs every scenario and appends one record to History/Compete/ (docs/benchmark.md#comparison-with-other-players).
compete() {
    local filter='.*' record='' dirty=''
    record_or_filter compete "$@"
    compete_requirements
    # Before building, which may touch tracked files.
    [[ -z $record ]] || dirty="$(dirty)"
    prepare Compete
    matching Compete "$filter" > /dev/null
    [[ -n ${FLOW_BENCH_APP:-} ]] || scripts/build.sh >&2
    scripts/make-fixtures.sh --bench >&2
    set_aside_defaults
    trap restore_defaults EXIT
    measure Compete "$filter"
    restore_defaults
    trap - EXIT
    bench Compete --command baseline --baseline-operation read --baseline "$last_run"
    [[ -n $record ]] || return 0

    local environment summary
    environment="$(environment "$dirty" | jq -c --argjson players "$(player_versions)" --arg display "$(main_display)" \
        '. + {players: $players, display: $display}')"
    summary="$(summarize "$last_run" "$environment" Compete)"
    # Without Flow there is nothing to compare; an unplaced window measures another drawable size.
    if ! jq -e 'any(.results[]; .test | startswith("flow-"))' <<< "$summary" > /dev/null; then
        echo "bench: no Flow results; not recorded" >&2
        exit 1
    fi
    if jq -e 'any(.results[]; .metric == "environment.windowPlaced" and .p25 < 1)' <<< "$summary" > /dev/null; then
        echo "bench: a window was not placed (Accessibility permission); not recorded" >&2
        exit 1
    fi
    mkdir -p "$compete_dir"
    echo "$summary" >> "$compete_dir/$machine.jsonl"
    # The results in docs/compete.md; bun test fails until they match History/Compete/.
    if ! (cd website && bun run --silent compete-doc); then
        echo "bench: docs/compete.md not updated; run \`bun --cwd website run compete-doc\`" >&2
    fi
    echo "bench: recorded ${compete_dir#"$root"/}/$machine.jsonl and docs/compete.md; commit them separately" >&2
}

# Fails before building and measuring if a requirement that only the end of a run would reveal is unmet.
compete_requirements() {
    local error
    # The same System Events UI scripting as `RunningPlayer.placeWindow()`; prompts for Automation if undecided.
    if ! error="$(osascript -e 'tell application "System Events" to count windows of (first process whose frontmost is true)' \
        2>&1 > /dev/null)"; then
        echo "bench: cannot place windows: ${error:-osascript failed}" >&2
        echo "bench: allow Accessibility (and Automation for System Events) for this terminal in System Settings > Privacy & Security" >&2
        exit "$incomplete"
    fi
    if [[ -n $record ]] && ! command -v bun > /dev/null; then
        echo "bench: compete --record needs bun to update docs/compete.md" >&2
        exit "$incomplete"
    fi
}

# Versions of the players compete found, keyed by scenario prefix; same lookup as Compete/Players.swift in `clean`.
player_versions() {
    local flow="${FLOW_BENCH_APP:-$root/build/release/Flow.app}" mpv
    mpv="$(PATH="$bench_path:/opt/homebrew/bin:/usr/local/bin" command -v mpv || true)"
    jq -n \
        --arg flow "$(bundle_version "$flow")" \
        --arg iina "$(bundle_version /Applications/IINA.app)" \
        --arg mpv "${mpv:+$("$mpv" --version | sed -nE '1s/^mpv v?([^ ]+).*/\1/p')}" \
        --arg vlc "$(bundle_version /Applications/VLC.app)" \
        --arg quicktime "$(bundle_version '/System/Applications/QuickTime Player.app')" \
        '{flow: $flow, iina: $iina, mpv: $mpv, vlc: $vlc, "quicktime-player": $quicktime} | with_entries(select(.value != ""))'
}

bundle_version() {
    [[ -d $1 ]] || return 0
    /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$1/Contents/Info.plist" 2> /dev/null || true
}

# Main display, e.g. `Color LCD 1512 x 982 @ 120.00Hz`: compositing and the display link follow it.
main_display() {
    system_profiler SPDisplaysDataType -json 2> /dev/null | jq -r '[.SPDisplaysDataType[].spdisplays_ndrvs[]?
        | select(.spdisplays_main == "spdisplays_yes") | "\(._name) \(._spdisplays_resolution)"][0] // ""'
}

# list [micro|playback|launch|compete]: the names filters match; one target prints them bare for scripts.
list() {
    local targets=() target
    [[ $# -le 1 ]] || usage_error "list takes at most one target: $*"
    case ${1:-} in
        '') targets=(Micro Playback Launch Compete) ;;
        micro) targets=(Micro) ;;
        playback) targets=(Playback) ;;
        launch) targets=(Launch) ;;
        compete) targets=(Compete) ;;
        *) usage_error "unknown list target '$1'; use micro, playback, launch, or compete" ;;
    esac
    prepare "${targets[@]}"
    if [[ ${#targets[@]} -eq 1 ]]; then
        names "${targets[0]}"
        return
    fi
    for target in "${targets[@]}"; do
        echo "$(tr '[:upper:]' '[:lower:]' <<< "$target"):"
        names "$target" | sed 's/^/  /'
    done
}

# compare [--against <record>] [size|micro|playback]: p50 of `last-run` against the latest History/ record or <record>,
# changed rows only.
compare() {
    local history="$history_dir/$machine.jsonl" against='' requested='' targets=("${baseline_targets[@]}")
    local target summary runs=() base label=History
    while [[ $# -gt 0 ]]; do
        case $1 in
            --against)
                [[ $# -ge 2 ]] || usage_error "--against needs a file"
                against=$2
                shift 2
                ;;
            size | micro | playback)
                [[ -z $requested ]] || usage_error "compare takes one target"
                requested=$1
                shift
                ;;
            *) usage_error "unknown compare argument '$1'; targets are size, micro, and playback" ;;
        esac
    done
    case $requested in
        size) targets=(Size) ;;
        micro) targets=(Micro) ;;
        playback) targets=(Playback) ;;
    esac
    if [[ -n $against ]]; then
        [[ -f $against ]] || { echo "bench: no $against" >&2; exit 1; }
        base="$(jq -c . "$against")" || exit 1
        label=Base
    else
        [[ -s $history ]] || { echo "bench: no ${history#"$root"/}" >&2; exit 1; }
        base="$(jq -sc 'max_by(.date)' "$history")"
    fi
    for target in "${targets[@]}"; do
        summary="Benchmarks/.benchmarkBaselines/$target/$last_run/summary.json"
        if [[ -f $summary ]]; then
            runs+=("$summary")
        elif [[ -n $requested ]]; then
            echo "bench: no $requested run; run \`scripts/bench.sh $requested\` first" >&2
            exit 1
        fi
    done
    [[ ${#runs[@]} -gt 0 ]] || { echo "bench: no run; run \`scripts/bench.sh\` first" >&2; exit 1; }
    jq -rn --argjson base "$base" --arg label "$label" --slurpfile runs <(cat "${runs[@]}") -f "$jq_dir/compare.jq"
}

# The `last-run` summaries of every target merged into one record, shaped like a History/ line. A record has one
# environment, so the runs must share the commit and toolchain; dirty if any is.
last_run_record() {
    local target summary runs=()
    for target in "${baseline_targets[@]}"; do
        summary="Benchmarks/.benchmarkBaselines/$target/$last_run/summary.json"
        [[ -f $summary ]] && runs+=("$summary")
    done
    [[ ${#runs[@]} -gt 0 ]] || { echo "bench: no run; run \`scripts/bench.sh\` first" >&2; exit 1; }
    if ! jq -se "map($same_run) | unique | length == 1" "${runs[@]}" > /dev/null; then
        echo "bench: the last runs differ in commit or toolchain; run them again together, e.g. \`scripts/bench.sh\`" >&2
        jq -r '"  \(.results[0].target // "?"): \(.commit[:12])\(if .dirty then " (dirty)" else "" end), \(.swift)"' \
            "${runs[@]}" >&2
        exit 1
    fi
    jq -sc '.[0] + {dirty: any(.[]; .dirty), results: map(.results[])}' "${runs[@]}"
}

record_baseline() {
    local fresh='' allow_dirty='' option
    for option in "$@"; do
        case $option in
            --fresh) fresh=1 ;;
            --allow-dirty) allow_dirty=1 ;;
            *) usage_error "unknown baseline option '$option'" ;;
        esac
    done
    # Before recording, which writes tracked files.
    local dirty environment target dir measured='' size_pid=''
    dirty="$(dirty)"
    if [[ $dirty == true && -z $allow_dirty ]]; then
        echo "bench: uncommitted changes; commit or stash them, or pass --allow-dirty to record them:" >&2
        git status --short -- . ':!*.md' | head -20 >&2
        exit 1
    fi
    environment="$(environment "$dirty")"
    # Until the new History/ record exists, the local baseline must not gate (has_baseline), even if recording fails.
    for target in "${baseline_targets[@]}"; do
        rm -f "Benchmarks/.benchmarkBaselines/$target/$machine/environment.json"
    done
    for target in "${baseline_targets[@]}"; do
        dir="Benchmarks/.benchmarkBaselines/$target"
        if [[ -z $fresh ]] && reusable "$target" "$environment"; then
            echo "bench: $target: reusing the last run ($(jq -r .date "$dir/$last_run/summary.json")); --fresh measures it again" >&2
            rm -rf "${dir:?}/$machine"
            mkdir -p "$dir/$machine"
            jq -c --arg name "$machine" '.baselineName = $name' "$dir/$last_run/results.json" > "$dir/$machine/results.json"
        else
            measured+=" $target"
        fi
    done

    # The archive builds alongside SwiftPM in its own derived data; both finish before measuring.
    if [[ "$measured " == *" Size "* ]]; then
        size_report &
        size_pid=$!
        trap 'pkill -P "$size_pid"; kill "$size_pid" 2> /dev/null || true' EXIT
    fi
    [[ "$measured " != *" Playback "* ]] || scripts/make-fixtures.sh --bench >&2
    # Reused targets too: `summarize` reads every baseline through its executable.
    prepare Micro Playback
    if [[ -n $size_pid ]]; then
        wait "$size_pid"
        trap - EXIT
    fi
    for target in $measured; do
        if ! FLOW_SIZE_REPORT="$size_report" record "$target" "$machine" '.*'; then
            echo "bench: $target did not finish; nothing recorded" >&2
            exit "$incomplete"
        fi
    done

    environment="$(environment "$dirty")"
    # Its date ties the local baseline to its History/ record (has_baseline).
    for target in "${baseline_targets[@]}"; do
        echo "$environment" > "Benchmarks/.benchmarkBaselines/$target/$machine/environment.json"
    done
    mkdir -p "$history_dir"
    summarize "$machine" "$environment" >> "$history_dir/$machine.jsonl"
    echo "bench: recorded baseline '$machine'; commit Benchmarks/History separately" >&2
}

# --- History

# Whether the working tree differs from HEAD; Markdown cannot affect the results.
dirty() {
    if [[ -z "$(git status --porcelain -- . ':!*.md')" ]]; then echo false; else echo true; fi
}

# environment <dirty>: package-benchmark records host and kernel only (docs/benchmark.md#baseline-and-gates).
environment() {
    jq -n \
        --arg commit "$(git rev-parse HEAD)" \
        --argjson dirty "$1" \
        --arg date "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        --arg chip "$(sysctl -n machdep.cpu.brand_string)" \
        --arg model "$(sysctl -n hw.model)" \
        --arg macOS "$(sw_vers -productVersion) ($(sw_vers -buildVersion))" \
        --arg xcode "$(xcodebuild -version 2> /dev/null | paste -sd ' ' -)" \
        --arg swift "$(swift --version 2>&1 | head -1)" \
        '{commit: $commit, dirty: $dirty, date: $date, chip: $chip, model: $model, macOS: $macOS, xcode: $xcode, swift: $swift}'
}

# summarize <stored baseline> <environment> [target...]: one JSONL record (summarize.jq) with p25–p99 per target, test,
# and metric. The influx export is unscaled and its unit labels autoscale per run, so divide by each benchmark's
# scalingFactor from results.json instead.
summarize() {
    local name=$1 environment=$2 target results scales='{}' targets=("${baseline_targets[@]}")
    [[ $# -le 2 ]] || targets=("${@:3}")
    for target in "${targets[@]}"; do
        results="Benchmarks/.benchmarkBaselines/$target/$name/results.json"
        [[ -f $results ]] || continue
        scales="$(jq -c --arg target "$target" --argjson scales "$scales" '.results as $r | $scales
            + ([range(0; $r | length; 2) | {key: "\($target)\t\($r[.].name)", value: ($r[. + 1][0].scalingFactor // 1)}]
            | from_entries)' "$results")" || return
    done
    for target in "${targets[@]}"; do
        [[ -f "Benchmarks/.benchmarkBaselines/$target/$name/results.json" ]] || continue
        bench --format influx "$target" --command baseline --baseline-operation read --baseline "$name" --path stdout
    done | awk -F, -v OFS='\t' '
        # Columns: target, ..., metric (7), unit, test (9, quoted if it has commas), then the last six from percentile.
        NF >= 15 && !/^#/ && $1 != "measurement" {
            test = $9
            for (i = 10; i <= NF - 6; i++) test = test "," $i
            gsub(/^"|"$/, "", test)
            print $1, test, $7, $(NF - 5), $(NF - 4), $(NF - 2)
        }' | jq -Rnc --arg baseline "$machine" --argjson environment "$environment" --argjson scales "$scales" \
        -f "$jq_dir/summarize.jq"
}

command=${1:-}
[[ $# -eq 0 ]] || shift
case $command in
    # One SwiftPM build for both; run_each runs each in a subshell.
    "") prepare Size Micro; run_each size micro ;;
    size) no_arguments size "$@"; size ;;
    micro) micro "$@" ;;
    playback) playback "$@" ;;
    launch) launch "$@" ;;
    compete) compete "$@" ;;
    compare) compare "$@" ;;
    last-run) no_arguments last-run "$@"; last_run_record ;;
    list) list "$@" ;;
    baseline) record_baseline "$@" ;;
    -h | --help) no_arguments "$command" "$@"; usage ;;
    *) usage_error "unknown command '$command'" ;;
esac
