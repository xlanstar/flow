import { Trans } from "@lingui/react/macro";
import { useDeferredValue } from "react";

import { Spinner } from "@/components/ui/spinner";
import { type Target, targets } from "@/lib/benchmark/schema";
import type { MachineSummary } from "@/lib/benchmark/summary";

import { SeriesByTest } from "./series-by-test";
import { SeriesTable } from "./series-table";
import { SizeReport } from "./size-report";
import { TrendFilterBar } from "./trend-filter-bar";
import { useBenchmarkSearch } from "./use-benchmark-search";
import { useSeriesFile } from "./use-series-file";

/** The trends of the selected target: filter bar, then every series that passes the filters. */
export function TrendSection({ machine }: { machine: MachineSummary }) {
    const [search] = useBenchmarkSearch();
    const available = targets.filter((t) => machine.targets.includes(t));
    const target: Target = available.includes(search.target) ? search.target : (available[0] ?? "Playback");
    const { data, error } = useSeriesFile(machine.baseline, target);
    const query = useDeferredValue(search.q);
    // Micro has a few metrics per test: a table scans faster than a card per metric. Size is deterministic and
    // mostly a breakdown of the bundle.
    const Trends = { Micro: SeriesTable, Playback: SeriesByTest, Size: SizeReport }[target];

    return (
        <section aria-labelledby="trends" className="flex flex-col gap-6">
            <h2 id="trends" className="sr-only">
                <Trans>Trends</Trans>
            </h2>
            <TrendFilterBar available={available} target={target} />
            {error ? (
                <p role="alert" className="text-destructive-foreground text-sm">
                    <Trans>Could not load the data:</Trans> {error.message}
                </p>
            ) : data ? (
                <Trends file={data} query={query} showConstant={search.constant} showDirty={search.dirty} />
            ) : (
                <output className="text-muted-foreground flex items-center gap-2 text-sm">
                    <Spinner aria-hidden="true" />
                    <Trans>Loading…</Trans>
                </output>
            )}
        </section>
    );
}
