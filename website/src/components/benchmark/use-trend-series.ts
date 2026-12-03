import { useMemo } from "react";

import { environmentChanges } from "@/lib/benchmark/environment";
import type { Series, SeriesFile } from "@/lib/benchmark/series";

import type { EnvironmentMark } from "./series-chart";

export interface TrendFilters {
    query: string;
    showConstant: boolean;
    showDirty: boolean;
}

/** Unchanged over at least two runs; a series with one value, e.g. a new scenario, has not had the chance to change. */
function isConstant(values: readonly (number | null)[]): boolean {
    const present = values.filter((value) => value !== null);
    return present.length > 1 && present.every((value) => value === present[0]);
}

/**
 * The shown runs, their environment changes, whether any is dirty, and the series that pass the filters, in file
 * order.
 */
export function useTrendSeries(file: SeriesFile, { query, showConstant, showDirty }: TrendFilters) {
    const { shown, changes, dirty } = useMemo(() => {
        const indices = file.runs.map((_, index) => index).filter((index) => showDirty || !file.runs[index]!.dirty);
        const runs = indices.map((index) => file.runs[index]!);
        return {
            shown: indices,
            changes: environmentChanges(runs).map(({ index, label }): EnvironmentMark => ({ x: index - 0.5, label })),
            dirty: runs.some((run) => run.dirty),
        };
    }, [file, showDirty]);

    const series = useMemo(() => {
        const needle = query.trim().toLowerCase();
        return file.series.filter((s) => {
            if (needle && !`${s.test} ${s.metric}`.toLowerCase().includes(needle)) return false;
            const values = shown.map((index) => s.p50[index] ?? null);
            // Renamed or removed scenarios and metrics stay in History but not on the page.
            if (values.at(-1) === null) return false;
            return showConstant || !isConstant(values);
        });
    }, [file, shown, query, showConstant]);

    /** Whether the shown series have a p90 threshold, for the legend. */
    const threshold = series.some((s) => s.threshold !== undefined);
    return { shown, changes, dirty, threshold, series };
}

/** Groups series by test, keeping the order of first appearance. */
export function groupByTest(series: readonly Series[]): [string, Series[]][] {
    const out = new Map<string, Series[]>();
    for (const s of series) {
        const list = out.get(s.test);
        if (list) list.push(s);
        else out.set(s.test, [s]);
    }
    return [...out];
}
