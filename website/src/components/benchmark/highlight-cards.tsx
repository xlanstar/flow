import { formatValue } from "@/lib/benchmark/format";
import type { MachineSummary } from "@/lib/benchmark/summary";

import { ChangeIndicator } from "./change-indicator";

/** The latest p50 of `lib/benchmark/highlights.ts`, with the change and threshold. */
export function HighlightCards({ machine }: { machine: MachineSummary }) {
    return (
        <section aria-labelledby="highlights">
            <h2 id="highlights" className="sr-only">
                重點指標
            </h2>
            <ul className="grid grid-cols-2 gap-3 sm:gap-4 lg:grid-cols-5">
                {machine.highlights.map((h) => (
                    <li
                        key={`${h.test}/${h.metric}`}
                        className="bg-card flex flex-col gap-1 rounded-2xl border px-4 py-3"
                        title={`${h.target} / ${h.test} / ${h.metric}`}
                    >
                        <span className="text-muted-foreground text-sm">{h.label}</span>
                        <span className="text-2xl font-semibold tracking-tight tabular-nums">
                            {formatValue(h.metric, h.p50)}
                        </span>
                        <span className="text-muted-foreground flex flex-wrap gap-x-3 gap-y-1 text-xs">
                            <span className="inline-flex items-center gap-1">
                                前次
                                <ChangeIndicator metric={h.metric} previous={h.previous} current={h.p50} />
                            </span>
                            {h.threshold !== undefined && <span>p90 門檻 {formatValue(h.metric, h.threshold)}</span>}
                        </span>
                    </li>
                ))}
            </ul>
        </section>
    );
}
