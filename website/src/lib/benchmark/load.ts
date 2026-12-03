// Build time only: reads Benchmarks/ of the checkout.
import { existsSync, readdirSync, readFileSync } from "node:fs";
import path from "node:path";

import { fileMemo } from "../file-memo.ts";
import { repoRoot } from "../project.ts";
import {
    type CompeteRun,
    type LaunchRun,
    parseCompeteHistory,
    parseHistory,
    parseLaunchHistory,
    resultKey,
    type Run,
} from "./schema.ts";
import { historyMetric, parseThresholdFile } from "./thresholds.ts";

const historyDir = path.join(repoRoot, "Benchmarks", "History");
const competeDir = path.join(historyDir, "Compete");
const launchDir = path.join(historyDir, "Launch");
const thresholdsDir = path.join(repoRoot, "Benchmarks", "Thresholds");

const historyMemo = fileMemo<Map<string, Run[]>>();
const competeMemo = fileMemo<Map<string, CompeteRun[]>>();
const launchMemo = fileMemo<Map<string, LaunchRun[]>>();

/** Runs of each baseline (machine), sorted by date. Shared: callers must not modify it. */
export function loadHistories(): Map<string, Run[]> {
    return loadJsonlDir(historyDir, historyMemo, parseHistory);
}

/** `compete --record` runs of each baseline, sorted by date. Shared: callers must not modify it. */
export function loadCompete(): Map<string, CompeteRun[]> {
    return loadJsonlDir(competeDir, competeMemo, parseCompeteHistory);
}

/** `launch --record` runs of each baseline, sorted by date. Shared: callers must not modify it. */
export function loadLaunch(): Map<string, LaunchRun[]> {
    return loadJsonlDir(launchDir, launchMemo, parseLaunchHistory);
}

function loadJsonlDir<T>(
    dir: string,
    memo: ReturnType<typeof fileMemo<Map<string, T[]>>>,
    parse: (text: string, file: string) => T[],
): Map<string, T[]> {
    if (!existsSync(dir)) return new Map();
    const files = readdirSync(dir)
        .filter((f) => f.endsWith(".jsonl"))
        .sort();
    return memo(dir, files, () => {
        const out = new Map<string, T[]>();
        for (const file of files) {
            const text = readFileSync(path.join(dir, file), "utf8");
            const runs = parse(text, path.relative(repoRoot, path.join(dir, file)));
            if (runs.length > 0) out.set(file.slice(0, -".jsonl".length), runs);
        }
        return out;
    });
}

/** Targets recorded for each baseline. */
export function historyTargets(): Map<string, string[]> {
    return new Map(
        [...loadHistories()].map(([baseline, runs]) => [
            baseline,
            [...new Set(runs.flatMap((run) => run.results.map((result) => result.target)))].sort(),
        ]),
    );
}

/** Runs of each baseline, `launch --record` runs, and the p90 thresholds keyed by `resultKey`. Shared: callers must not
 * modify them. */
export function loadBenchmark(): {
    histories: Map<string, Run[]>;
    launch: Map<string, LaunchRun[]>;
    thresholds: Map<string, number>;
} {
    const histories = loadHistories();
    const launch = loadLaunch();
    return { histories, launch, thresholds: loadThresholds([...histories.values(), ...launch.values()]) };
}

let warned = false;

/** p90 thresholds keyed by `resultKey`, in History metric names. */
function loadThresholds(histories: readonly (readonly Run[])[]): Map<string, number> {
    const out = new Map<string, number>();
    if (!existsSync(thresholdsDir)) return out;
    const known = new Set<string>();
    for (const runs of histories) {
        for (const run of runs) for (const result of run.results) known.add(resultKey(result));
    }
    const unmatched: string[] = [];
    for (const file of readdirSync(thresholdsDir).sort()) {
        const name = parseThresholdFile(file);
        if (!name) continue;
        const json = JSON.parse(readFileSync(path.join(thresholdsDir, file), "utf8")) as Record<string, unknown>;
        for (const [key, value] of Object.entries(json)) {
            if (typeof value !== "number") continue;
            const id = resultKey({ ...name, metric: historyMetric(key) });
            out.set(id, value);
            if (known.size > 0 && !known.has(id)) unmatched.push(`${file}: ${key}`);
        }
    }
    if (unmatched.length > 0 && !warned) {
        warned = true;
        console.warn(
            `benchmark: thresholds without History metric (map them in thresholds.ts):\n  ${unmatched.join("\n  ")}`,
        );
    }
    return out;
}
