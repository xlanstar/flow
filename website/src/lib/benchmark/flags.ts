// Series worth a look on /benchmark. Run-to-run noise flags dozens of series against the previous run, so a
// regression must be worse than every recent run, and beyond the noise band from their median.
import { metricDirection, noiseBand } from "./direction";
import type { Series } from "./series";

/** How many earlier runs a regression must be worse than. */
export const regressionWindow = 5;

export interface Flags {
    /** The latest p90 exceeds the threshold. */
    overThreshold: boolean;
    /** Relative change of the latest p50 from the median of the window, when worse than every run in it. */
    regression?: number;
}

function median(values: readonly number[]): number {
    const sorted = values.toSorted((a, b) => a - b);
    const middle = Math.floor(sorted.length / 2);
    return sorted.length % 2 === 1 ? sorted[middle]! : (sorted[middle - 1]! + sorted[middle]!) / 2;
}

/** Relative change of the last value from the window before it, when a regression; needs two earlier values. */
export function regression(metric: string, values: readonly (number | null)[]): number | undefined {
    const direction = metricDirection(metric);
    const current = values.at(-1);
    if (direction === "none" || current === null || current === undefined) return undefined;
    const window = values
        .slice(0, -1)
        .filter((value) => value !== null)
        .slice(-regressionWindow);
    if (window.length < 2) return undefined;
    const lower = direction === "lower";
    if (lower ? current <= Math.max(...window) : current >= Math.min(...window)) return undefined;
    const base = median(window);
    // From 0, any regression counts: counters must stay 0.
    if (base === 0) return lower ? Number.POSITIVE_INFINITY : Number.NEGATIVE_INFINITY;
    const change = (current - base) / Math.abs(base);
    return Math.abs(change) < noiseBand ? undefined : change;
}

/** Flags of `series` over the shown runs; the latest shown run must have the series. */
export function seriesFlags(series: Series, shown: readonly number[]): Flags {
    const latest = shown.at(-1);
    const p90 = latest === undefined ? null : (series.p90[latest] ?? null);
    return {
        overThreshold: series.threshold !== undefined && p90 !== null && p90 > series.threshold,
        regression: regression(
            series.metric,
            shown.map((index) => series.p50[index] ?? null),
        ),
    };
}

export function isFlagged(flags: Flags): boolean {
    return flags.overThreshold || flags.regression !== undefined;
}

/** Anchor of a series card; test and metric names may contain characters invalid in a URL fragment. */
export function seriesAnchor(series: Pick<Series, "test" | "metric">): string {
    return `series-${series.test}-${series.metric}`.replace(/[^\w.-]/g, "-");
}
