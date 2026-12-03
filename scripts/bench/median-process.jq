# Stored baseline of `scripts/bench.sh` record for Micro: per benchmark, the process with the median instruction count
# p50. $summaries: each process's summary.json; $results: each process's results.json, in the same order; $name: the
# baseline name.
($summaries | map(.results | map(select(.metric == "Instructions") | {key: .test, value: .p50}) | from_entries)) as $p50
| ($results | map(.results as $r | [range(0; $r | length; 2) | {key: $r[.].name, value: [$r[.], $r[. + 1]]}] | from_entries))
    as $tests
| $results[0] + {baselineName: $name, results: [$tests[0] | keys[] as $test
    | [range(0; $p50 | length) | {run: ., p50: ($p50[.][$test] // 0)}] | sort_by(.p50) | .[length / 2 | floor].run
    | $tests[.][$test][]]}
