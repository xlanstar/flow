import { Trans } from "@lingui/react/macro";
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
    const change = formatChange(flags.regression);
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
                    {flags.overThreshold && (
                        <span>
                            <Trans>p90 over threshold</Trans>
                        </span>
                    )}
                    {flags.regression !== undefined && (
                        <span className="tabular-nums">
                            {Number.isFinite(flags.regression) ? (
                                <Trans>
                                    {change} from the median of the last {regressionWindow}
                                </Trans>
                            ) : (
                                <Trans>was 0</Trans>
                            )}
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
    const restCount = rest.length;
    return (
        <section aria-labelledby="regressions" className="bg-card flex flex-col gap-2 rounded-2xl border p-4">
            <div className="flex flex-col gap-0.5 px-2">
                <h3 id="regressions" className="flex items-center gap-2 text-sm font-medium">
                    <Trans>Needs attention</Trans>
                    <span className="bg-muted rounded-full px-1.5 text-xs tabular-nums">
                        {items.length}
                        <span className="sr-only">
                            {" "}
                            <Trans>series</Trans>
                        </span>
                    </span>
                </h3>
                <p className="text-muted-foreground text-xs">
                    <Trans>
                        Series whose p90 is over the threshold, or whose latest run is worse than each of the last{" "}
                        {regressionWindow} and at least 1% from their median.
                    </Trans>
                </p>
            </div>
            {items.length === 0 ? (
                <p className="text-muted-foreground px-2 text-sm">
                    <Trans>No series needs attention.</Trans>
                </p>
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
                                <Trans>{restCount} more</Trans>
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
