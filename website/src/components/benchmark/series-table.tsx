import { Trans, useLingui } from "@lingui/react/macro";
import { ChevronRightIcon } from "lucide-react";
import { Fragment, useMemo, useState } from "react";

import { Table, TableBody, TableCell, TableHeader, TableRow } from "@/components/ui/table";
import { TooltipProvider } from "@/components/ui/tooltip";
import { directionLabels, metricDirection } from "@/lib/benchmark/direction";
import { seriesFlags } from "@/lib/benchmark/flags";
import { formatValue } from "@/lib/benchmark/format";
import type { Series, SeriesFile } from "@/lib/benchmark/series";

import { ChangeIndicator } from "./change-indicator";
import { FlagMarker } from "./flag-marker";
import { NoSeries } from "./series-by-test";
import { SeriesCard } from "./series-card";
import { SeriesChartLegend } from "./series-chart";
import { compareBy, type Sort, SortableHead } from "./sortable-head";
import { Sparkline } from "./sparkline";
import { groupByTest, type TrendFilters, useTrendSeries } from "./use-trend-series";

function MetricCell({ series, shown }: { series: Series | undefined; shown: number[] }) {
    if (!series) return <span className="text-muted-foreground">—</span>;
    const values = shown.map((index) => series.p50[index] ?? null);
    const present = values.filter((value) => value !== null);
    const latest = present.at(-1);
    return (
        <div className="flex items-center justify-end gap-3">
            <Sparkline values={values} />
            <div className="flex min-w-20 flex-col items-end gap-1">
                <span className="flex items-center gap-1.5">
                    <FlagMarker
                        series={series}
                        latestP90={series.p90[shown.at(-1)!] ?? null}
                        flags={seriesFlags(series, shown)}
                    />
                    <span className="font-medium tabular-nums">{formatValue(series.metric, latest)}</span>
                </span>
                <ChangeIndicator
                    metric={series.metric}
                    previous={present.at(-2)}
                    current={latest}
                    className="text-xs"
                />
            </div>
        </div>
    );
}

/** One row per test and one column per metric; a row expands to the full charts. For targets with few metrics per test. */
export function SeriesTable({ file, ...filters }: { file: SeriesFile } & TrendFilters) {
    const { t, i18n } = useLingui();
    const { shown, changes, dirty, threshold, series } = useTrendSeries(file, filters);
    const [open, setOpen] = useState<ReadonlySet<string>>(new Set());
    // `null` is the test column.
    const [sortBy, setSort] = useState<Sort<string | null>>(null);

    const { rows, metrics, cells, sort } = useMemo(() => {
        // A filtered-out series, e.g. a constant one, still fills its cell when its row and column are shown.
        const byKey = new Map(
            file.series
                .filter((s) => s.p50[shown.at(-1)!] != null)
                .map((s) => [`${s.test}\u0000${s.metric}`, s] as const),
        );
        const tests = groupByTest(series).map(([test]) => test);
        const columns = [...new Set(series.map((s) => s.metric))].sort();
        // A metric the filters hid falls back to the natural order.
        const active = sortBy && (sortBy.key === null || columns.includes(sortBy.key)) ? sortBy : null;
        let ordered = tests;
        if (active?.key === null) {
            if (active.direction === "descending") ordered = tests.toReversed();
        } else if (active) {
            const latest = (test: string) => byKey.get(`${test}\u0000${active.key}`)?.p50[shown.at(-1)!] ?? undefined;
            ordered = tests.toSorted((a, b) => compareBy(latest(a), latest(b), active.direction));
        }
        return { rows: ordered, metrics: columns, cells: byKey, sort: active };
    }, [file, series, shown, sortBy]);

    if (rows.length === 0) return <NoSeries showConstant={filters.showConstant} />;

    const toggle = (test: string) =>
        setOpen((prev) => {
            const next = new Set(prev);
            if (!next.delete(test)) next.add(test);
            return next;
        });

    return (
        <div className="flex flex-col gap-4">
            <SeriesChartLegend threshold={threshold} dirty={dirty} environment={changes.length > 0} />
            <TooltipProvider>
                <Table variant="card">
                    <caption className="sr-only">
                        <Trans>The latest p50 of each test and its change from the run before</Trans>
                    </caption>
                    <TableHeader>
                        <TableRow>
                            <SortableHead sort={sort} sortKey={null} first="ascending" onSort={setSort}>
                                Test
                            </SortableHead>
                            {metrics.map((metric) => (
                                <SortableHead
                                    key={metric}
                                    sort={sort}
                                    sortKey={metric}
                                    onSort={setSort}
                                    className="text-end"
                                >
                                    <span className="flex flex-col items-end gap-1">
                                        <span className="text-foreground font-mono">{metric}</span>
                                        <span className="text-xs font-normal">
                                            {i18n._(directionLabels[metricDirection(metric)])}
                                        </span>
                                    </span>
                                </SortableHead>
                            ))}
                        </TableRow>
                    </TableHeader>
                    <TableBody>
                        {rows.map((test) => {
                            const expanded = open.has(test);
                            const list = metrics.flatMap((metric) => cells.get(`${test}\u0000${metric}`) ?? []);
                            return (
                                <Fragment key={test}>
                                    <TableRow>
                                        <TableCell>
                                            {/* Stretched over the row, so a click anywhere toggles it. */}
                                            <button
                                                type="button"
                                                aria-expanded={expanded}
                                                onClick={() => toggle(test)}
                                                className="group focus-visible:ring-ring flex items-center gap-1.5 rounded-sm font-mono outline-none after:absolute after:inset-0 focus-visible:ring-2"
                                            >
                                                <ChevronRightIcon
                                                    aria-hidden="true"
                                                    className="text-muted-foreground size-4 transition-transform group-aria-expanded:rotate-90"
                                                />
                                                {test}
                                            </button>
                                        </TableCell>
                                        {metrics.map((metric) => (
                                            <TableCell key={metric} className="text-end">
                                                <MetricCell
                                                    series={cells.get(`${test}\u0000${metric}`)}
                                                    shown={shown}
                                                />
                                            </TableCell>
                                        ))}
                                    </TableRow>
                                    {expanded && (
                                        <TableRow>
                                            <TableCell colSpan={metrics.length + 1} className="p-4 whitespace-normal">
                                                <ul
                                                    aria-label={t`Charts of ${test}`}
                                                    className="grid gap-4 md:grid-cols-2 2xl:grid-cols-3"
                                                >
                                                    {list.map((s) => (
                                                        <li key={s.metric}>
                                                            <SeriesCard
                                                                flags={seriesFlags(s, shown)}
                                                                series={s}
                                                                runs={file.runs}
                                                                shown={shown}
                                                                changes={changes}
                                                            />
                                                        </li>
                                                    ))}
                                                </ul>
                                            </TableCell>
                                        </TableRow>
                                    )}
                                </Fragment>
                            );
                        })}
                    </TableBody>
                </Table>
            </TooltipProvider>
        </div>
    );
}
