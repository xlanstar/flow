import type { MessageDescriptor } from "@lingui/core";
import { msg } from "@lingui/core/macro";
import { Plural, Trans, useLingui } from "@lingui/react/macro";
import { cn } from "cn";
import type { TOCItemType } from "fumadocs-core/toc";
import { ChevronRightIcon } from "lucide-react";
import { Fragment, type ComponentProps, useMemo, useState } from "react";

import { Toc, TocCollapsible, TocProvider } from "@/components/docs/toc";
import { Accordion, AccordionItem, AccordionPanel, AccordionTrigger } from "@/components/ui/accordion";
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from "@/components/ui/table";
import { Tooltip, TooltipPopup, TooltipTrigger } from "@/components/ui/tooltip";
import { groupByCategory } from "@/lib/benchmark/category";
import { changeTone, type Tone } from "@/lib/benchmark/direction";
import { formatChange, formatDelta, formatValue, relativeChange } from "@/lib/benchmark/format";
import type { Series, SeriesFile } from "@/lib/benchmark/series";
import {
    composition,
    type ModuleGroup,
    moduleGroup,
    moduleGroupLabels,
    type Segment,
    type SizeEvent,
    sizeEvents,
    sizeName,
} from "@/lib/benchmark/size";
import { dateFormats } from "@/lib/date";
import { repoUrl } from "@/lib/site";

import { ChangeIndicator } from "./change-indicator";
import { NoSeries } from "./series-by-test";
import { SeriesCard } from "./series-card";
import { SeriesChartLegend } from "./series-chart";
import { compareBy, type Sort, SortableHead } from "./sortable-head";
import { Sparkline } from "./sparkline";
import { type TrendFilters, useTrendSeries } from "./use-trend-series";

const eventCount = 5;

const toneClasses: Record<Tone, string> = {
    better: "text-success-foreground",
    worse: "text-destructive-foreground",
    neutral: "text-muted-foreground",
};

const shades = {
    frameworks: ["bg-info", "bg-info/75", "bg-info/55", "bg-info/40"],
    resources: ["bg-warning", "bg-warning/75", "bg-warning/55", "bg-warning/40"],
};

function segmentKind(segment: Segment): keyof typeof shades | "executable" | "rest" {
    if (segment.metric === "executable.sliceBytes") return "executable";
    if (segment.metric.startsWith("frameworks.")) return "frameworks";
    // Metallibs are resources the script counts apart.
    if (/^(metallibs|resources)\./.test(segment.metric)) return "resources";
    return "rest";
}

/** Hue by kind, a shade per item by size; the list beside the bar names each. */
function segmentClasses(segments: readonly Segment[]): string[] {
    const used = { frameworks: 0, resources: 0 };
    return segments.map((segment) => {
        const kind = segmentKind(segment);
        if (kind === "executable") return "bg-signal";
        if (kind === "rest") return "bg-muted-foreground/40";
        const list = shades[kind];
        return list[Math.min(used[kind]++, list.length - 1)]!;
    });
}

function valuesAt(series: readonly Series[], index: number | undefined): Map<string, number> {
    const out = new Map<string, number>();
    if (index === undefined) return out;
    for (const s of series) {
        const value = s.p50[index];
        if (value != null) out.set(s.metric, value);
    }
    return out;
}

function Delta({ metric, from, to }: { metric: string; from: number | undefined; to: number | undefined }) {
    if (from === undefined || to === undefined) return <span className="text-muted-foreground">—</span>;
    const tone = changeTone(metric, from, to);
    return (
        <span className={cn("tabular-nums", toneClasses[tone])}>
            {formatDelta(metric, to - from)}
            {/* Below 0.05%, the percentage would round to 0. */}
            {from !== 0 && Math.abs((to - from) / from) >= 0.0005 && (
                <span className="text-muted-foreground ms-1 text-xs">{formatChange(relativeChange(from, to))}</span>
            )}
        </span>
    );
}

/** Share of the total; a small rest reads `<1%`, not `0%`. */
function formatShare(share: number): string {
    return share > 0 && share < 0.01 ? "<1%" : `${Math.round(share * 100)}%`;
}

function LabelText({ label }: { label: Segment["label"] }) {
    const { i18n } = useLingui();
    return typeof label === "string" ? label : i18n._(label);
}

/** The rest's label; hovering or focusing it lists what the rest holds. */
function RestLabel({ segment }: { segment: Segment }) {
    return (
        <Tooltip>
            <TooltipTrigger className="focus-visible:ring-ring min-w-0 flex-1 truncate rounded-sm text-start font-mono underline decoration-dotted underline-offset-2 outline-none focus-visible:ring-2">
                <LabelText label={segment.label} />
            </TooltipTrigger>
            <TooltipPopup>
                <ul className="flex flex-col gap-0.5 py-0.5">
                    {segment.parts!.map((part) => (
                        <li key={part.metric} className="flex justify-between gap-4">
                            <span className="font-mono">
                                <LabelText label={part.label} />
                            </span>
                            <span className="tabular-nums">{formatValue("totalBytes", part.value)}</span>
                        </li>
                    ))}
                </ul>
            </TooltipPopup>
        </Tooltip>
    );
}

function Composition({
    latest,
    previous,
}: {
    latest: ReadonlyMap<string, number>;
    previous: ReadonlyMap<string, number>;
}) {
    const current = composition(latest);
    if (!current) return null;
    const classes = segmentClasses(current.segments);
    const segments = current.segments.map((segment, index) => ({ ...segment, className: classes[index]! }));
    return (
        <section aria-labelledby="size-composition" className="bg-card flex flex-col gap-4 rounded-2xl border p-4">
            <div className="flex items-start justify-between gap-3">
                <h3 id="size-composition" className="text-sm font-medium">
                    <Trans>Composition</Trans>
                </h3>
                <div className="flex flex-col items-end">
                    <span className="text-2xl font-semibold tracking-tight tabular-nums">
                        {formatValue("totalBytes", current.total)}
                    </span>
                    <ChangeIndicator
                        metric="totalBytes"
                        previous={previous.get("totalBytes")}
                        current={current.total}
                        className="text-xs"
                    />
                </div>
            </div>
            <div aria-hidden="true" className="bg-muted flex h-3 gap-px overflow-hidden rounded-full">
                {segments.map((segment) => (
                    <span
                        key={segment.metric}
                        className={segment.className}
                        style={{ width: `${(segment.value / current.total) * 100}%` }}
                    />
                ))}
            </div>
            {/* One column while the card shares the row with the TOC and Events, so names fit. */}
            <ul className="grid gap-x-6 gap-y-1.5 text-sm sm:grid-cols-2 lg:grid-cols-1 2xl:grid-cols-2">
                {segments.map((segment) => (
                    <li key={segment.metric} className="flex items-center gap-2">
                        <span aria-hidden="true" className={cn("size-2.5 shrink-0 rounded-sm", segment.className)} />
                        {segment.parts ? (
                            <RestLabel segment={segment} />
                        ) : (
                            <span className="min-w-0 flex-1 truncate font-mono" title={segment.metric}>
                                <LabelText label={segment.label} />
                            </span>
                        )}
                        <span className="tabular-nums">{formatValue("totalBytes", segment.value)}</span>
                        <span className="text-muted-foreground w-12 text-end text-xs tabular-nums">
                            {formatShare(segment.value / current.total)}
                        </span>
                    </li>
                ))}
            </ul>
        </section>
    );
}

/** Under the h3 of the section; the commit links out beside the trigger, as a link cannot sit in a button. */
function EventHeading({ commit, children, className, ...props }: ComponentProps<"h4"> & { commit: string }) {
    return (
        <h4 className={cn(className, "items-center gap-3")} {...props}>
            <a
                className="font-mono text-sm underline underline-offset-2"
                href={`${repoUrl}/commit/${commit}`}
                target="_blank"
                rel="noopener noreferrer"
            >
                {commit.slice(0, 7)}
            </a>
            {children}
        </h4>
    );
}

function EventItem({ event }: { event: SizeEvent }) {
    const { i18n } = useLingui();
    const commit = event.run.commit.slice(0, 7);
    return (
        <AccordionItem value={`${event.run.commit}-${event.run.date}`}>
            <AccordionTrigger header={<EventHeading commit={event.run.commit} />} className="py-3 font-normal">
                <span className="flex min-w-0 flex-1 flex-wrap items-baseline gap-x-3 gap-y-0.5">
                    <span className="sr-only">
                        <Trans>Changes of {commit}</Trans>
                    </span>
                    <time dateTime={event.run.date} className="text-muted-foreground text-xs tabular-nums">
                        {dateFormats(i18n.locale).mediumDateTime.format(new Date(event.run.date))}
                    </time>
                    {event.run.dirty && <span className="rounded border px-1 text-[10px]">dirty</span>}
                    <span className="ms-auto flex items-baseline gap-3">
                        {event.changes.length > 0 && (
                            <span className="text-muted-foreground text-xs">
                                <Plural value={event.changes.length} one="# change" other="# changes" />
                            </span>
                        )}
                        <span>
                            <span className="sr-only">
                                <Trans>Total size</Trans>{" "}
                            </span>
                            <Delta metric="totalBytes" from={0} to={event.total} />
                        </span>
                    </span>
                </span>
            </AccordionTrigger>
            <AccordionPanel className="pb-3">
                {event.changes.length > 0 && (
                    // Clears the chevron, so the deltas line up with the total above.
                    <ul className="flex flex-col gap-0.5 pe-8 text-xs">
                        {event.changes.map((change) => (
                            <li key={change.metric} className="flex justify-between gap-3">
                                <span className="min-w-0 truncate font-mono" title={change.metric}>
                                    {sizeName(change.metric)}
                                </span>
                                <Delta metric={change.metric} from={0} to={change.delta} />
                            </li>
                        ))}
                    </ul>
                )}
            </AccordionPanel>
        </AccordionItem>
    );
}

function Events({ events }: { events: readonly SizeEvent[] }) {
    return (
        <section aria-labelledby="size-events" className="bg-card flex flex-col gap-1 rounded-2xl border p-4">
            <h3 id="size-events" className="text-sm font-medium">
                <Trans>Recent changes</Trans>
            </h3>
            {events.length === 0 ? (
                <p className="text-muted-foreground text-sm">
                    <Trans>Nothing changed between the shown records.</Trans>
                </p>
            ) : (
                <Accordion multiple>
                    {events.map((event) => (
                        <EventItem key={`${event.run.commit}-${event.run.date}`} event={event} />
                    ))}
                </Accordion>
            )}
        </section>
    );
}

type SortKey = "value" | "previous" | "first";

const sortLabels: Record<SortKey, MessageDescriptor> = {
    value: msg`Size`,
    previous: msg`From previous`,
    first: msg`From first`,
};

interface Row {
    series: Series;
    values: (number | null)[];
    first?: number;
    previous?: number;
    latest?: number;
}

function sortValue(row: Row, key: SortKey): number | undefined {
    if (row.latest === undefined) return undefined;
    if (key === "value") return row.latest;
    const base = key === "previous" ? row.previous : row.first;
    return base === undefined ? undefined : row.latest - base;
}

function SizeTable({
    id,
    title,
    rows,
    sort,
    onSort,
    file,
    shown,
    changes,
}: {
    id: string;
    title: string;
    rows: readonly Row[];
    sort: Sort<SortKey>;
    onSort: (sort: Sort<SortKey>) => void;
    file: SeriesFile;
    shown: number[];
    changes: Parameters<typeof SeriesCard>[0]["changes"];
}) {
    const { i18n } = useLingui();
    const [open, setOpen] = useState<ReadonlySet<string>>(new Set());
    const toggle = (metric: string) =>
        setOpen((prev) => {
            const next = new Set(prev);
            if (!next.delete(metric)) next.add(metric);
            return next;
        });
    const sorted = sort
        ? rows.toSorted((a, b) => compareBy(sortValue(a, sort.key), sortValue(b, sort.key), sort.direction))
        : rows;
    return (
        <section aria-labelledby={id} className="flex flex-col gap-3">
            <h3 id={id} className="text-sm font-medium">
                {title}
                <span className="bg-muted ms-2 rounded-full px-1.5 text-xs tabular-nums">
                    {rows.length}
                    <span className="sr-only">
                        {" "}
                        <Trans>series</Trans>
                    </span>
                </span>
            </h3>
            <Table variant="card" className="min-w-2xl table-fixed">
                <colgroup>
                    <col />
                    <col className="w-28" />
                    <col className="w-36" />
                    <col className="w-36" />
                    <col className="w-24" />
                </colgroup>
                <TableHeader>
                    <TableRow>
                        <TableHead>
                            <Trans>Name</Trans>
                        </TableHead>
                        {(["value", "previous", "first"] as const).map((key) => (
                            <SortableHead key={key} sort={sort} sortKey={key} onSort={onSort} className="text-end">
                                {i18n._(sortLabels[key])}
                            </SortableHead>
                        ))}
                        <TableHead className="text-end">
                            <Trans>Trend</Trans>
                        </TableHead>
                    </TableRow>
                </TableHeader>
                <TableBody>
                    {sorted.map((row) => {
                        const { metric } = row.series;
                        const expanded = open.has(metric);
                        return (
                            <Fragment key={metric}>
                                <TableRow>
                                    <TableCell className="truncate">
                                        {/* Stretched over the row, so a click anywhere toggles it. */}
                                        <button
                                            type="button"
                                            aria-expanded={expanded}
                                            onClick={() => toggle(metric)}
                                            title={metric}
                                            className="group focus-visible:ring-ring flex max-w-full items-center gap-1.5 rounded-sm font-mono outline-none after:absolute after:inset-0 focus-visible:ring-2"
                                        >
                                            <ChevronRightIcon
                                                aria-hidden="true"
                                                className="text-muted-foreground size-4 shrink-0 transition-transform group-aria-expanded:rotate-90"
                                            />
                                            <span className="truncate">{sizeName(metric)}</span>
                                        </button>
                                    </TableCell>
                                    <TableCell className="text-end tabular-nums">
                                        {formatValue(metric, row.latest)}
                                    </TableCell>
                                    <TableCell className="text-end">
                                        <Delta metric={metric} from={row.previous} to={row.latest} />
                                    </TableCell>
                                    <TableCell className="text-end">
                                        <Delta metric={metric} from={row.first} to={row.latest} />
                                    </TableCell>
                                    <TableCell>
                                        <span className="flex justify-end">
                                            <Sparkline values={row.values} minSpan={0} step />
                                        </span>
                                    </TableCell>
                                </TableRow>
                                {expanded && (
                                    <TableRow>
                                        <TableCell colSpan={5} className="p-4 whitespace-normal">
                                            <SeriesCard
                                                series={row.series}
                                                runs={file.runs}
                                                shown={shown}
                                                changes={changes}
                                                deterministic
                                            />
                                        </TableCell>
                                    </TableRow>
                                )}
                            </Fragment>
                        );
                    })}
                </TableBody>
            </Table>
        </section>
    );
}

/** Size as a report: the bundle's composition, recent changes, then every metric in sortable tables. */
export function SizeReport({ file, ...filters }: { file: SeriesFile } & TrendFilters) {
    const { t, i18n } = useLingui();
    const { shown, changes, dirty, threshold, series } = useTrendSeries(file, filters);
    const [sort, setSort] = useState<Sort<SortKey>>({ key: "value", direction: "descending" });

    const { latest, previous, events } = useMemo(
        () => ({
            latest: valuesAt(file.series, shown.at(-1)),
            previous: valuesAt(file.series, shown.at(-2)),
            events: sizeEvents(file.series, file.runs, shown, eventCount),
        }),
        [file, shown],
    );

    const tables = useMemo(() => {
        const row = (s: Series): Row => {
            const values = shown.map((index) => s.p50[index] ?? null);
            const present = values.filter((value) => value !== null);
            return { series: s, values, first: present[0], previous: present.at(-2), latest: present.at(-1) };
        };
        return groupByCategory(series, (s) => s.metric).flatMap(([category, list]) => {
            if (category.id !== "modules")
                return [{ id: category.id, title: i18n._(category.label), rows: list.map(row) }];
            return (Object.keys(moduleGroupLabels) as ModuleGroup[]).flatMap((group) => {
                const members = list.filter((s) => moduleGroup(s.metric) === group);
                return members.length > 0
                    ? [
                          {
                              id: `modules-${group}`,
                              title: `${i18n._(category.label)}: ${i18n._(moduleGroupLabels[group])}`,
                              rows: members.map(row),
                          },
                      ]
                    : [];
            });
        });
    }, [series, shown, i18n]);

    const toc = useMemo<TOCItemType[]>(
        () =>
            tables.map((table) => ({
                url: `#size-${table.id}`,
                depth: 2,
                title: (
                    <span className="flex justify-between gap-2">
                        <span className="truncate" title={table.title}>
                            {table.title}
                        </span>
                        <span className="tabular-nums">
                            {table.rows.length}
                            <span className="sr-only">
                                {" "}
                                <Trans>series</Trans>
                            </span>
                        </span>
                    </span>
                ),
            })),
        [tables],
    );

    // The same layout as SeriesByTest: the table navigation beside the content from xl, collapsed above it below.
    return (
        <TocProvider toc={toc}>
            <div className="xl:grid xl:grid-cols-[13rem_minmax(0,1fr)] xl:gap-10">
                {/* Below the filter bar, which is sticky from md. */}
                <div className="sticky top-[calc(3.5rem+var(--filter-bar-height,0px)+1.5rem)] flex max-h-[calc(100svh-3.5rem-var(--filter-bar-height,0px)-3rem)] self-start max-xl:hidden">
                    <Toc toc={toc} title={t`Categories`} className="min-w-0 flex-1" />
                </div>
                <div className="flex min-w-0 flex-col gap-10">
                    <div className="grid items-start gap-4 lg:grid-cols-2">
                        <Composition latest={latest} previous={previous} />
                        <Events events={events} />
                    </div>
                    {tables.length === 0 ? (
                        <NoSeries showConstant={filters.showConstant} />
                    ) : (
                        <>
                            <div className="flex flex-col gap-4">
                                <SeriesChartLegend
                                    band={false}
                                    threshold={threshold}
                                    dirty={dirty}
                                    environment={changes.length > 0}
                                />
                                <TocCollapsible toc={toc} title={t`Categories`} />
                            </div>
                            {tables.map((table) => (
                                <SizeTable
                                    key={table.id}
                                    id={`size-${table.id}`}
                                    title={table.title}
                                    rows={table.rows}
                                    sort={sort}
                                    onSort={setSort}
                                    file={file}
                                    shown={shown}
                                    changes={changes}
                                />
                            ))}
                        </>
                    )}
                </div>
            </div>
        </TocProvider>
    );
}
