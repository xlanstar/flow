import { ChevronRightIcon } from "lucide-react";

import { Collapsible, CollapsiblePanel, CollapsibleTrigger } from "@/components/ui/collapsible";
import { type Flags, regressionWindow, seriesAnchor } from "@/lib/benchmark/flags";
import { formatChange, formatValue } from "@/lib/benchmark/format";
import type { Series } from "@/lib/benchmark/series";

/** Shown before the rest collapse; a noisy run can flag dozens. */
const visibleCount = 8;

export interface FlaggedSeries {
    series: Series;
    flags: Flags;
    latest: number | null;
}

function severity({ flags }: FlaggedSeries): number {
    return (flags.overThreshold ? 1e9 : 0) + Math.abs(flags.regression ?? 0);
}

function Item({ item, onNavigate }: { item: FlaggedSeries; onNavigate: (series: Series) => void }) {
    const { series, flags, latest } = item;
    return (
        <li>
            <a
                href={`#${seriesAnchor(series)}`}
                onClick={() => onNavigate(series)}
                className="hover:bg-accent grid grid-cols-[minmax(0,1fr)_auto] items-baseline gap-x-4 gap-y-0.5 rounded-md px-2 py-1.5 text-sm transition-colors sm:grid-cols-[minmax(0,1fr)_6rem_auto]"
            >
                <span className="min-w-0 truncate font-mono">
                    <span className="text-muted-foreground">{series.test} / </span>
                    {series.metric}
                </span>
                <span className="text-end tabular-nums max-sm:hidden">{formatValue(series.metric, latest)}</span>
                <span className="text-destructive-foreground flex flex-wrap justify-end gap-x-2 text-xs">
                    {flags.overThreshold && <span>p90 超過門檻</span>}
                    {flags.regression !== undefined && (
                        <span className="tabular-nums">
                            {Number.isFinite(flags.regression)
                                ? `${formatChange(flags.regression)}（對前 ${regressionWindow} 次中位數）`
                                : "原為 0"}
                        </span>
                    )}
                </span>
            </a>
        </li>
    );
}

/** Series over their p90 threshold or worse than every recent run, most severe first; each links to its card. */
export function RegressionSummary({
    items,
    onNavigate,
}: {
    items: readonly FlaggedSeries[];
    onNavigate: (series: Series) => void;
}) {
    const sorted = items.toSorted((a, b) => severity(b) - severity(a));
    const rest = sorted.slice(visibleCount);
    return (
        <section aria-labelledby="regressions" className="bg-card flex flex-col gap-2 rounded-2xl border p-4">
            <div className="flex flex-col gap-0.5 px-2">
                <h3 id="regressions" className="flex items-center gap-2 text-sm font-medium">
                    需要注意
                    <span className="bg-muted rounded-full px-1.5 text-xs tabular-nums">
                        {items.length}
                        <span className="sr-only"> 個序列</span>
                    </span>
                </h3>
                <p className="text-muted-foreground text-xs">
                    p90 超過門檻，或最新一次比前 {regressionWindow} 次都差、且偏離其中位數 1% 以上的序列。
                </p>
            </div>
            {items.length === 0 ? (
                <p className="text-muted-foreground px-2 text-sm">沒有需要注意的序列。</p>
            ) : (
                <>
                    <ul className="flex flex-col">
                        {sorted.slice(0, visibleCount).map((item) => (
                            <Item key={seriesAnchor(item.series)} item={item} onNavigate={onNavigate} />
                        ))}
                    </ul>
                    {rest.length > 0 && (
                        <Collapsible className="flex flex-col">
                            <CollapsibleTrigger className="group text-muted-foreground hover:text-foreground flex items-center gap-1.5 self-start rounded-md px-2 py-1 text-sm transition-colors">
                                <ChevronRightIcon
                                    aria-hidden="true"
                                    className="size-4 transition-transform group-data-panel-open:rotate-90"
                                />
                                其餘 {rest.length} 個
                            </CollapsibleTrigger>
                            <CollapsiblePanel className="h-auto transition-none">
                                <ul className="flex flex-col">
                                    {rest.map((item) => (
                                        <Item key={seriesAnchor(item.series)} item={item} onNavigate={onNavigate} />
                                    ))}
                                </ul>
                            </CollapsiblePanel>
                        </Collapsible>
                    )}
                </>
            )}
        </section>
    );
}
