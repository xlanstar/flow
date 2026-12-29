import { useLingui } from "@lingui/react/macro";
import { useMemo } from "react";

import { directionLabels, metricDirection } from "@/lib/benchmark/direction";
import type { Flags } from "@/lib/benchmark/flags";
import { formatValue } from "@/lib/benchmark/format";
import type { Series, SeriesFile } from "@/lib/benchmark/series";

import { ChangeIndicator } from "./change-indicator";
import { FlagMarker } from "./flag-marker";
import { MountWhenVisible } from "./mount-when-visible";
import { type EnvironmentMark, SeriesChart, type SeriesChartPoint, seriesChartHeight } from "./series-chart";

/**
 * One series: metric, direction, latest p50 and change, and its chart; `id` is a link target. `flags` mark the value
 * when it needs attention, which needs a `TooltipProvider` above.
 */
export function SeriesCard({
    series,
    runs,
    shown,
    changes,
    deterministic,
    id,
    flags,
}: {
    series: Series;
    runs: SeriesFile["runs"];
    shown: number[];
    changes: EnvironmentMark[];
    deterministic?: boolean;
    id?: string;
    flags?: Flags;
}) {
    const { i18n } = useLingui();
    const points = useMemo<SeriesChartPoint[]>(
        () =>
            shown.map((index, x) => ({
                x,
                run: runs[index]!,
                p25: series.p25[index] ?? null,
                p50: series.p50[index] ?? null,
                p75: series.p75[index] ?? null,
                p90: series.p90[index] ?? null,
                p99: series.p99[index] ?? null,
                samples: series.samples[index] ?? null,
            })),
        [series, runs, shown],
    );
    const present = points.filter((point) => point.p50 !== null);
    const latest = present.at(-1);
    const previous = present.at(-2);
    return (
        // The margin covers the header above the focusable chart, so focus scrolls the whole card into view.
        <article id={id} className="bg-card flex flex-col gap-3 rounded-2xl border p-4 **:scroll-mt-14">
            <header className="flex items-start justify-between gap-3">
                <div className="flex min-w-0 flex-col gap-0.5">
                    <h4 className="font-mono text-sm break-all">{series.metric}</h4>
                    <span className="text-muted-foreground text-xs">
                        {i18n._(directionLabels[metricDirection(series.metric)])}
                    </span>
                </div>
                <div className="flex shrink-0 flex-col items-end">
                    <span className="flex items-center gap-1.5">
                        {flags && <FlagMarker series={series} latestP90={latest?.p90 ?? null} flags={flags} />}
                        <span className="font-semibold tabular-nums">{formatValue(series.metric, latest?.p50)}</span>
                    </span>
                    <ChangeIndicator
                        metric={series.metric}
                        previous={previous?.p50}
                        current={latest?.p50}
                        className="text-xs"
                    />
                </div>
            </header>
            <MountWhenVisible height={seriesChartHeight}>
                <SeriesChart
                    metric={series.metric}
                    points={points}
                    threshold={series.threshold}
                    changes={changes}
                    deterministic={deterministic}
                />
            </MountWhenVisible>
        </article>
    );
}
