# History/ record (docs/benchmark.md#baseline-and-gates) from `scripts/bench.sh` summarize.
# Input (-R): "<target>\t<test>\t<metric>\t<percentile>\t<value>\t<samples>" lines from BenchmarkTool's influx export.
# $baseline: baseline name; $environment: environment object; $scales: {"<target>\t<test>": scalingFactor}.
# Values are per scaled iteration in base units (ns for Time metrics, otherwise counts).
[inputs | split("\t") | select(.[3] | IN("25.0", "50.0", "75.0", "90.0", "99.0"))
    | ($scales["\(.[0])\t\(.[1])"] // 1) as $scale
    | {target: .[0], test: .[1], metric: .[2], p: ("p" + (.[3] | rtrimstr(".0"))),
        value: ((.[4] | tonumber) / $scale * 1000 | round / 1000), samples: (.[5] | tonumber)}]
| group_by([.target, .test, .metric])
| map(.[0] as $first | {target: $first.target, test: $first.test, metric: $first.metric, samples: $first.samples}
    + (map({key: .p, value}) | from_entries))
| {baseline: $baseline} + $environment + {results: .}
