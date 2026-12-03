# Markdown diff for `scripts/bench.sh compare`: p50 of each run against $base, changed rows only.
# $base: History/-format record; $label: its name in the output; $runs: `last-run` summary.json records.
def ref: "`\(.commit[:7])`\(if .dirty then " (dirty)" else "" end), \(.date[:10])";
def key: "\(.target)\t\(.test)\t\(.metric)";
def num: if . == null then "–" else tostring end;
def delta($a; $b):
    if $a == null or $b == null then "–"
    elif $a == 0 then (if $b == 0 then "0%" else "new" end)
    else ((($b - $a) / $a * 1000 | round / 10) as $d | "\(if $d > 0 then "+" else "" end)\($d)%") end;
# Only tests in the run, since playback takes a filter.
($runs | map(.results[] | "\(.target)\t\(.test)") | unique) as $tests
| ($base.results | map(select("\(.target)\t\(.test)" | IN($tests[])) | {key: key, value: .p50}) | from_entries)
    as $old
| ($runs | map(.results[] | {key: key, value: .p50}) | from_entries) as $new
| ([$old, $new | keys[]] | unique) as $keys
| [$keys[] | select($old[.] != $new[.])] as $changed
| "## Benchmark `\($base.baseline)`\n",
  "- \($label): \($base | ref)",
  ($runs[] | "- \(.results[0].target): \(ref)"),
  "- p50 in History units (Time in ns); \($keys | length - ($changed | length)) unchanged rows omitted\n",
  if $changed == [] then "No changes." else
    "| Target | Test | Metric | Baseline | Run | Δ |",
    "| --- | --- | --- | ---: | ---: | ---: |",
    ($changed[] | split("\t") as [$target, $test, $metric] | $old[.] as $a | $new[.] as $b
        | "| \($target) | \($test) | \($metric) | \($a | num) | \($b | num) | \(delta($a; $b)) |")
  end
