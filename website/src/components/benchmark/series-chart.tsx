import { Trans, useLingui } from "@lingui/react/macro";
import { areaY, type ChartCurve, defineChart, dot, lineY, ruleX, ruleY } from "@tanstack/charts";
import { Chart } from "@tanstack/charts/react/tooltip";
import { scaleLinear } from "@tanstack/charts/scales/linear";
import { tooltip } from "@tanstack/charts/tooltip";
import { useMemo } from "react";

import { formatValue } from "@/lib/benchmark/format";
import type { SeriesRun } from "@/lib/benchmark/series";
import { dateFormats } from "@/lib/date";
import { repoUrl } from "@/lib/site";

export interface SeriesChartPoint {
    /** Position among the shown runs; equally spaced, as runs are irregular in time. */
    x: number;
    run: SeriesRun;
    p25: number | null;
    p50: number | null;
    p75: number | null;
    p90: number | null;
    p99: number | null;
    samples: number | null;
}

export interface EnvironmentMark {
    /** Between the runs before and after the change. */
    x: number;
    label: string;
}

export const seriesChartHeight = 220;

// Shared with SeriesChartLegend; line style, not hue, tells the marks apart.
const changeDashArray = "3 3";
const thresholdDashArray = "6 4";
const p90DashArray = "1.5 3";

/** The date of a run; its time when the run before is on the same day. */
function tickLabel(locale: string, points: readonly SeriesChartPoint[], x: number): string {
    const { monthDay, hourMinute } = dateFormats(locale);
    const run = points[x]?.run;
    if (!run) return "";
    const date = new Date(run.date);
    const before = points[x - 1]?.run;
    if (before && monthDay.format(new Date(before.date)) === monthDay.format(date)) return hourMinute.format(date);
    return monthDay.format(date);
}

/** Up to `count` evenly spaced run positions from `start` for x ticks. */
function tickPositions(start: number, length: number, count = 6): number[] {
    const step = Math.max(1, Math.ceil((length - start) / count));
    const out: number[] = [];
    for (let x = start; x < length; x += step) out.push(x);
    return out;
}

/** Holds each value until the next run: a deterministic value changes at a commit, not gradually between runs. */
const stepAfter: ChartCurve = {
    line: (points) => points.map(([x, y], i) => (i === 0 ? `M${x},${y}` : `H${x}V${y}`)).join(""),
    area: (top, bottom) => {
        const forward = top.map(([x, y], i) => (i === 0 ? `M${x},${y}` : `H${x}V${y}`)).join("");
        const back = bottom
            .toReversed()
            .map(([x, y], i) => (i === 0 ? `L${x},${y}` : `V${y}H${x}`))
            .join("");
        return `${forward}${back}Z`;
    },
};

/**
 * Draws p50 with its p25–p75 band from the first run with a value; p90 and the threshold only when the series has a
 * p90 threshold. `deterministic` series have no spread and change at a commit: no band, and a step line.
 */
export function SeriesChart({
    metric,
    points,
    threshold,
    changes,
    deterministic = false,
}: {
    metric: string;
    points: SeriesChartPoint[];
    threshold?: number;
    changes: EnvironmentMark[];
    deterministic?: boolean;
}) {
    const { t, i18n } = useLingui();
    const { locale } = i18n;
    const definition = useMemo(() => {
        const valid = points.filter((point) => point.p50 !== null);
        // A metric added later would leave the left of the chart empty.
        const start = Math.max(
            0,
            points.findIndex((point) => point.p50 !== null),
        );
        const shownChanges = changes.filter((change) => change.x > start);
        const curve = deterministic ? stepAfter : undefined;
        const clean = valid.filter((point) => !point.run.dirty);
        const dirty = valid.filter((point) => point.run.dirty);
        const p90 = threshold === undefined ? [] : points.filter((point) => point.p90 !== null);
        const length = points.length;
        return defineChart({
            marks: [
                ...(deterministic
                    ? []
                    : [areaY(valid, { x: "x", y1: "p25", y2: "p75", fill: "var(--color-signal)", fillOpacity: 0.12 })]),
                // Labels would overlap where changes are close; the tooltip names them.
                ruleX(shownChanges, {
                    x: "x",
                    stroke: "currentColor",
                    strokeOpacity: 0.45,
                    strokeDasharray: changeDashArray,
                }),
                ...(threshold === undefined
                    ? []
                    : [
                          ruleY([threshold], {
                              stroke: "var(--color-destructive)",
                              strokeOpacity: 0.8,
                              strokeDasharray: thresholdDashArray,
                          }),
                      ]),
                lineY(p90, {
                    x: "x",
                    y: "p90",
                    stroke: "var(--color-signal)",
                    strokeOpacity: 0.7,
                    strokeWidth: 1.25,
                    strokeDasharray: p90DashArray,
                    curve,
                }),
                lineY(valid, { x: "x", y: "p50", stroke: "var(--color-signal)", strokeWidth: 1.75, curve }),
                dot(clean, { x: "x", y: "p50", r: 3, fill: "var(--color-signal)" }),
                // Dirty runs: hollow.
                dot(dirty, {
                    x: "x",
                    y: "p50",
                    r: 3.5,
                    fill: "var(--color-background)",
                    stroke: "var(--color-signal)",
                    strokeWidth: 1.5,
                }),
            ],
            scales: {
                x: {
                    scale: scaleLinear().domain([start - 0.5, Math.max(start + 0.5, length - 0.5)]),
                    axis: {
                        ticks: {
                            values: tickPositions(start, length),
                            format: (x: number) => tickLabel(locale, points, x),
                        },
                    },
                },
                y: {
                    scale: scaleLinear,
                    nice: true,
                    grid: { strokeOpacity: 0.08 },
                    // More digits than the cards, so close ticks stay distinct.
                    axis: { ticks: { count: 4, format: (y: number) => formatValue(metric, y, 4) } },
                },
            },
            focus: "nearest-x",
            maxFocusDistance: Number.POSITIVE_INFINITY,
            tooltip: { use: tooltip, motion: false },
        });
    }, [points, threshold, changes, metric, deterministic, locale]);

    return (
        <Chart
            definition={definition}
            height={seriesChartHeight}
            initialWidth={480}
            ariaLabel={t`p50 of ${metric} over time`}
            className="text-muted-foreground text-xs"
            renderTooltipBody={({ points: focused, pinned }) => {
                const point = focused
                    .map((p) => p.datum)
                    .find(
                        (datum): datum is SeriesChartPoint =>
                            typeof datum === "object" && datum !== null && "run" in datum,
                    );
                if (!point) return null;
                const change = changes.find((c) => c.x === point.x - 0.5);
                return (
                    <div className="flex min-w-48 flex-col gap-1 text-xs">
                        <div className="flex items-center justify-between gap-3">
                            {pinned ? (
                                <a
                                    className="font-mono underline underline-offset-2"
                                    href={`${repoUrl}/commit/${point.run.commit}`}
                                    target="_blank"
                                    rel="noopener noreferrer"
                                >
                                    {point.run.commit.slice(0, 7)}
                                </a>
                            ) : (
                                <span className="font-mono">{point.run.commit.slice(0, 7)}</span>
                            )}
                            {point.run.dirty && <span className="rounded border px-1 text-[10px]">dirty</span>}
                        </div>
                        <div className="text-muted-foreground">
                            {dateFormats(locale).mediumDateTime.format(new Date(point.run.date))}
                        </div>
                        {change && (
                            <div className="text-muted-foreground">
                                <Trans>Environment change:</Trans> {change.label}
                            </div>
                        )}
                        {deterministic ? (
                            <div className="mt-1 font-mono text-sm font-medium">{formatValue(metric, point.p50)}</div>
                        ) : (
                            <>
                                <div className="mt-1 font-mono text-sm font-medium">
                                    p50 {formatValue(metric, point.p50)}
                                </div>
                                <div className="text-muted-foreground font-mono">
                                    p25–p75 {formatValue(metric, point.p25)} – {formatValue(metric, point.p75)}
                                </div>
                                <div className="text-muted-foreground font-mono">
                                    p90 {formatValue(metric, point.p90)}&emsp;p99 {formatValue(metric, point.p99)}
                                </div>
                                <div className="text-muted-foreground">
                                    <Trans>Samples</Trans> {point.samples ?? "—"}
                                </div>
                            </>
                        )}
                        {!pinned && (
                            <div className="text-muted-foreground mt-1 text-[10px]">
                                <Trans>Click to pin, then open the commit</Trans>
                            </div>
                        )}
                    </div>
                );
            }}
        />
    );
}

function LegendItem({ label, children }: { label: string; children: React.ReactNode }) {
    return (
        <li className="flex items-center gap-1.5">
            <svg aria-hidden="true" width="20" height="12" viewBox="0 0 20 12" className="shrink-0 overflow-visible">
                {children}
            </svg>
            {label}
        </li>
    );
}

/** One legend for every SeriesChart on the page; only the marks the shown charts draw. */
export function SeriesChartLegend({
    band = true,
    threshold,
    dirty,
    environment,
}: {
    band?: boolean;
    threshold: boolean;
    dirty: boolean;
    /** Whether the shown runs have an environment change. */
    environment: boolean;
}) {
    const { t } = useLingui();
    return (
        <ul aria-label={t`Legend`} className="text-muted-foreground flex flex-wrap gap-x-4 gap-y-1 text-xs">
            <LegendItem label={band ? "p50" : t`Value`}>
                <line x1="0" y1="6" x2="20" y2="6" stroke="var(--color-signal)" strokeWidth="1.75" />
                <circle cx="10" cy="6" r="3" fill="var(--color-signal)" />
            </LegendItem>
            {band && (
                <LegendItem label="p25–p75">
                    <rect x="0" y="1" width="20" height="10" fill="var(--color-signal)" fillOpacity="0.12" />
                </LegendItem>
            )}
            {threshold && (
                <>
                    <LegendItem label="p90">
                        <line
                            x1="0"
                            y1="6"
                            x2="20"
                            y2="6"
                            stroke="var(--color-signal)"
                            strokeOpacity="0.7"
                            strokeWidth="1.25"
                            strokeDasharray={p90DashArray}
                        />
                    </LegendItem>
                    <LegendItem label={t`p90 threshold`}>
                        <line
                            x1="0"
                            y1="6"
                            x2="20"
                            y2="6"
                            stroke="var(--color-destructive)"
                            strokeOpacity="0.8"
                            strokeDasharray={thresholdDashArray}
                        />
                    </LegendItem>
                </>
            )}
            {dirty && (
                <LegendItem label={t`Dirty record`}>
                    <circle
                        cx="10"
                        cy="6"
                        r="3.5"
                        fill="var(--color-background)"
                        stroke="var(--color-signal)"
                        strokeWidth="1.5"
                    />
                </LegendItem>
            )}
            {environment && (
                <LegendItem label={t`Environment change`}>
                    <line
                        x1="10"
                        y1="0"
                        x2="10"
                        y2="12"
                        stroke="currentColor"
                        strokeOpacity="0.45"
                        strokeDasharray={changeDashArray}
                    />
                </LegendItem>
            )}
        </ul>
    );
}
