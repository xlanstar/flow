import type { I18n } from "@lingui/core";

import { markdownTable } from "../markdown-table";
import { githubBlob, siteUrl } from "../site";
import { benchmarkUrl, markdownUrl } from "../urls";
import { directionLabels, metricDirection } from "./direction";
import { shortSwift, shortXcode } from "./environment";
import { formatChange, formatValue, relativeChange } from "./format";
import { highlights } from "./highlights";
import { type Result, resultKey, type Run } from "./schema";

export interface Highlight {
    target: string;
    test: string;
    metric: string;
    p50?: number;
    /** p50 of the previous run with this metric. */
    previous?: number;
    threshold?: number;
}

export interface MachineSummary {
    baseline: string;
    chip: string;
    model: string;
    macOS: string;
    xcode: string;
    swift: string;
    date: string;
    commit: string;
    dirty: boolean;
    runs: number;
    targets: string[];
    highlights: Highlight[];
}

/** The gate machine (docs/benchmark.md#baseline-and-gates). */
const defaultBaseline = "m4-max";

/** The machine of `baseline`, else the gate machine, else the first. */
export function pickMachine(machines: MachineSummary[], baseline: string | undefined): MachineSummary | undefined {
    return (
        machines.find((m) => m.baseline === baseline) ??
        machines.find((m) => m.baseline === defaultBaseline) ??
        machines[0]
    );
}

/** The latest result of each metric and the one of the run before it. */
function latestPairs(runs: readonly Run[]): Map<string, { latest: Result; previous?: Result }> {
    const out = new Map<string, { latest: Result; previous?: Result }>();
    for (let i = runs.length - 1; i >= 0; i--) {
        for (const result of runs[i]!.results) {
            const key = resultKey(result);
            const pair = out.get(key);
            if (!pair) out.set(key, { latest: result });
            else pair.previous ??= result;
        }
    }
    return out;
}

/** Machines of `histories`; highlights also read their `launch --record` runs. */
export function summarize(
    histories: Map<string, Run[]>,
    thresholds: Map<string, number>,
    launch: Map<string, Run[]> = new Map(),
): MachineSummary[] {
    return [...histories].map(([baseline, runs]) => {
        const last = runs.at(-1)!;
        const pairs = latestPairs(runs);
        const highlightPairs = new Map([...pairs, ...latestPairs(launch.get(baseline) ?? [])]);
        return {
            baseline,
            chip: last.chip,
            model: last.model,
            macOS: last.macOS,
            xcode: shortXcode(last.xcode),
            swift: shortSwift(last.swift),
            date: last.date,
            commit: last.commit,
            dirty: last.dirty,
            runs: runs.length,
            targets: [...new Set(runs.flatMap((run) => run.results.map((r) => r.target)))].sort(),
            highlights: highlights.map(({ target, test, metric }) => {
                const key = resultKey({ target, test, metric });
                const pair = highlightPairs.get(key);
                return {
                    target,
                    test,
                    metric,
                    p50: pair?.latest.p50,
                    previous: pair?.previous?.p50,
                    threshold: thresholds.get(key),
                };
            }),
        };
    });
}

/** `/benchmark.md`: the latest results of each machine, in English; `i18n` is the English instance. */
export function benchmarkMarkdown(histories: Map<string, Run[]>, thresholds: Map<string, number>, i18n: I18n): string {
    const out = [
        "# Flow Benchmark",
        "",
        `URL: ${siteUrl}${benchmarkUrl}`,
        "",
        `> The latest \`scripts/bench.sh baseline\` results of each machine. Method and metrics: ${siteUrl}${markdownUrl("benchmark")}. Δ is the change of p50 from the run before. Comparison with IINA, mpv, VLC, and QuickTime Player: ${siteUrl}${markdownUrl("compete")}.`,
    ];
    if (histories.size === 0) out.push("", "No records.");
    for (const summary of summarize(histories, thresholds)) {
        const runs = histories.get(summary.baseline)!;
        out.push(
            "",
            `## ${summary.baseline}`,
            "",
            `- Chip: ${summary.chip} (${summary.model})`,
            `- macOS ${summary.macOS}, ${summary.xcode}, ${summary.swift}`,
            `- Latest: ${summary.date}, commit ${summary.commit}${summary.dirty ? " (dirty)" : ""}`,
            `- Records: ${summary.runs}, raw file ${githubBlob(`Benchmarks/History/${summary.baseline}.jsonl`)}`,
        );
        const pairs = latestPairs(runs);
        for (const target of summary.targets) {
            const rows = [...pairs.values()]
                .filter(({ latest }) => latest.target === target)
                .sort(
                    (a, b) =>
                        a.latest.test.localeCompare(b.latest.test) || a.latest.metric.localeCompare(b.latest.metric),
                )
                .map(({ latest, previous }) => {
                    const threshold = thresholds.get(resultKey(latest));
                    return [
                        latest.test,
                        `\`${latest.metric}\``,
                        i18n._(directionLabels[metricDirection(latest.metric)]),
                        formatValue(latest.metric, latest.p50),
                        formatValue(latest.metric, latest.p90) +
                            (threshold === undefined ? "" : ` (threshold ${formatValue(latest.metric, threshold)})`),
                        formatChange(relativeChange(previous?.p50, latest.p50)),
                    ];
                });
            out.push(
                "",
                `### ${target}`,
                "",
                markdownTable(["Test", "Metric", "Direction", "p50", "p90", "Δ"], rows, [
                    "left",
                    "left",
                    "left",
                    "right",
                    "right",
                    "right",
                ]),
            );
        }
    }
    return `${out.join("\n")}\n`;
}
