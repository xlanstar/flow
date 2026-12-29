import { Plural, Trans, useLingui } from "@lingui/react/macro";
import type { TOCItemType } from "fumadocs-core/toc";
import { ChevronRightIcon } from "lucide-react";
import { useMemo, useState } from "react";
import { flushSync } from "react-dom";

import { Toc, TocCollapsible, TocProvider } from "@/components/docs/toc";
import { Collapsible, CollapsiblePanel, CollapsibleTrigger } from "@/components/ui/collapsible";
import { TooltipProvider } from "@/components/ui/tooltip";
import { categoryOf, groupByCategory } from "@/lib/benchmark/category";
import { type Flags, isFlagged, seriesAnchor, seriesFlags } from "@/lib/benchmark/flags";
import type { Series, SeriesFile } from "@/lib/benchmark/series";

import { type FlaggedSeries, RegressionSummary } from "./regression-summary";
import { SeriesCard } from "./series-card";
import { SeriesChartLegend } from "./series-chart";
import { groupByTest, type TrendFilters, useTrendSeries } from "./use-trend-series";

/** Heading id; test names may contain characters invalid in a URL fragment. */
function testHeadingId(test: string): string {
    return `test-${test.replace(/[^\w.-]/g, "-")}`;
}

/** Empty state shared by the trend layouts. */
export function NoSeries({ showConstant }: { showConstant: boolean }) {
    return (
        <output className="text-muted-foreground block py-10 text-center text-sm">
            <Trans>No series matches.</Trans>{" "}
            {!showConstant && <Trans>Turn on “Unchanged series” under “Show” to see all.</Trans>}
        </output>
    );
}

function panelKey(series: Series): string {
    return `${series.test}\u0000${categoryOf(series.metric).id}`;
}

/** Series grouped by test, then by metric category; with what needs attention and the test navigation. */
export function SeriesByTest({ file, ...filters }: { file: SeriesFile } & TrendFilters) {
    const { i18n } = useLingui();
    const { shown, changes, dirty, threshold, series } = useTrendSeries(file, filters);
    const groups = useMemo(() => groupByTest(series), [series]);
    const flagged = useMemo(
        () =>
            series.flatMap((s): FlaggedSeries[] => {
                const flags = seriesFlags(s, shown);
                return isFlagged(flags) ? [{ series: s, flags, latest: s.p50[shown.at(-1)!] ?? null }] : [];
            }),
        [series, shown],
    );
    const flagsOf = useMemo(() => new Map<Series, Flags>(flagged.map((f) => [f.series, f.flags])), [flagged]);
    const flaggedPanels = useMemo(() => {
        const out = new Map<string, number>();
        for (const { series: s } of flagged) out.set(panelKey(s), (out.get(panelKey(s)) ?? 0) + 1);
        return out;
    }, [flagged]);

    // Searching for a metric should not leave the matches collapsed; starting or clearing a search resets toggles.
    const searching = filters.query.trim() !== "";
    const [toggles, setToggles] = useState({ searching, open: new Map<string, boolean>() });
    if (toggles.searching !== searching) setToggles({ searching, open: new Map() });
    const setOpen = (key: string, open: boolean) =>
        setToggles((prev) => ({ ...prev, open: new Map(prev.open).set(key, open) }));
    // Opens the panel before the browser follows the link, so the card is there to scroll to.
    const reveal = (s: Series) => flushSync(() => setOpen(panelKey(s), true));

    const toc = useMemo<TOCItemType[]>(
        () =>
            groups.map(([test, list]) => ({
                url: `#${testHeadingId(test)}`,
                depth: 2,
                title: (
                    <span className="flex justify-between gap-2">
                        <span className="truncate font-mono">{test}</span>
                        <span className="tabular-nums">
                            {list.length}
                            <span className="sr-only">
                                {" "}
                                <Trans>series</Trans>
                            </span>
                        </span>
                    </span>
                ),
            })),
        [groups],
    );

    if (series.length === 0) return <NoSeries showConstant={filters.showConstant} />;
    return (
        <TocProvider toc={toc}>
            <TooltipProvider>
                <div className="xl:grid xl:grid-cols-[13rem_minmax(0,1fr)] xl:gap-10">
                    {/* Below the filter bar, which is sticky from md. */}
                    <div className="sticky top-[calc(3.5rem+var(--filter-bar-height,0px)+1.5rem)] flex max-h-[calc(100svh-3.5rem-var(--filter-bar-height,0px)-3rem)] self-start max-xl:hidden">
                        <Toc toc={toc} title="Test" className="min-w-0 flex-1" />
                    </div>
                    <div className="flex min-w-0 flex-col gap-10">
                        <div className="flex flex-col gap-4">
                            <RegressionSummary items={flagged} onNavigate={reveal} />
                            <SeriesChartLegend threshold={threshold} dirty={dirty} environment={changes.length > 0} />
                            <TocCollapsible toc={toc} title="Test" />
                        </div>
                        {groups.map(([test, list]) => (
                            <section key={test} aria-labelledby={testHeadingId(test)} className="flex flex-col gap-4">
                                <h3 id={testHeadingId(test)} className="font-mono text-sm font-medium">
                                    {test}
                                </h3>
                                {groupByCategory(list, (s) => s.metric).map(([category, items], index) => {
                                    const key = panelKey(items[0]!);
                                    const attention = flaggedPanels.get(key) ?? 0;
                                    return (
                                        <Collapsible
                                            key={category.id}
                                            open={toggles.open.get(key) ?? (searching || index === 0)}
                                            onOpenChange={(open) => setOpen(key, open)}
                                            className="flex flex-col gap-3"
                                        >
                                            <CollapsibleTrigger className="group text-muted-foreground hover:text-foreground flex items-center gap-1.5 self-start rounded-md py-1 pe-2 text-sm transition-colors">
                                                <ChevronRightIcon
                                                    aria-hidden="true"
                                                    className="size-4 transition-transform group-data-panel-open:rotate-90"
                                                />
                                                {i18n._(category.label)}
                                                <span className="bg-muted rounded-full px-1.5 text-xs tabular-nums">
                                                    {items.length}
                                                    <span className="sr-only">
                                                        {" "}
                                                        <Trans>series</Trans>
                                                    </span>
                                                </span>
                                                {attention > 0 && (
                                                    <span className="text-destructive-foreground text-xs tabular-nums">
                                                        <Plural
                                                            value={attention}
                                                            one="# needs attention"
                                                            other="# need attention"
                                                        />
                                                    </span>
                                                )}
                                            </CollapsibleTrigger>
                                            {/* No height animation: overflow must stay visible for chart tooltips. */}
                                            <CollapsiblePanel className="h-auto overflow-visible transition-none">
                                                <ul className="grid gap-4 md:grid-cols-2 2xl:grid-cols-3">
                                                    {items.map((s) => (
                                                        <li key={s.metric}>
                                                            <SeriesCard
                                                                id={seriesAnchor(s)}
                                                                flags={flagsOf.get(s)}
                                                                series={s}
                                                                runs={file.runs}
                                                                shown={shown}
                                                                changes={changes}
                                                            />
                                                        </li>
                                                    ))}
                                                </ul>
                                            </CollapsiblePanel>
                                        </Collapsible>
                                    );
                                })}
                            </section>
                        ))}
                    </div>
                </div>
            </TooltipProvider>
        </TocProvider>
    );
}
