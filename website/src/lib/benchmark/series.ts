import { resultKey, type Run } from "./schema";

export interface SeriesRun {
    commit: string;
    dirty: boolean;
    date: string;
    macOS: string;
    xcode: string;
    swift: string;
    model: string;
}

type Column = (number | null)[];

export interface Series {
    test: string;
    metric: string;
    threshold?: number;
    p25: Column;
    p50: Column;
    p75: Column;
    p90: Column;
    p99: Column;
    samples: Column;
}

/** `/benchmark/<baseline>/<target>.json`: columns of the same length as `runs`, `null` where a run lacks the metric. */
export interface SeriesFile {
    runs: SeriesRun[];
    series: Series[];
}

const columns = ["p25", "p50", "p75", "p90", "p99", "samples"] as const;

export function buildSeriesFile(runs: readonly Run[], target: string, thresholds: Map<string, number>): SeriesFile {
    const included = runs.filter((run) => run.results.some((r) => r.target === target));
    const byKey = new Map<string, Series>();
    included.forEach((run, index) => {
        for (const result of run.results) {
            if (result.target !== target) continue;
            const key = resultKey(result);
            let series = byKey.get(key);
            if (!series) {
                const empty = (): Column => Array.from({ length: included.length }, () => null);
                series = {
                    test: result.test,
                    metric: result.metric,
                    threshold: thresholds.get(key),
                    p25: empty(),
                    p50: empty(),
                    p75: empty(),
                    p90: empty(),
                    p99: empty(),
                    samples: empty(),
                };
                byKey.set(key, series);
            }
            for (const column of columns) series[column][index] = result[column];
        }
    });
    return {
        runs: included.map(({ commit, dirty, date, macOS, xcode, swift, model }) => ({
            commit,
            dirty,
            date,
            macOS,
            xcode,
            swift,
            model,
        })),
        series: [...byKey.values()].sort((a, b) => a.test.localeCompare(b.test) || a.metric.localeCompare(b.metric)),
    };
}
