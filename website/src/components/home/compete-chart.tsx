import type { MessageDescriptor } from "@lingui/core";
import { msg } from "@lingui/core/macro";
import { Trans, useLingui } from "@lingui/react/macro";
import { cn } from "cn";

import type { CompeteHero } from "@/lib/benchmark/compete-hero";
import { formatList } from "@/lib/format-list";

import { useReveal } from "./reveal";

const metricLabels: Record<string, MessageDescriptor> = {
    "total.powerMilliwatts": msg`CPU power`,
    "total.cpuPercentX100": msg`CPU`,
    "total.gpuPercentX100": msg`GPU (including WindowServer)`,
    "player.physFootprintBytes": msg`Memory`,
};

/**
 * One column per metric: the ratio to the closest rival, then a line per player on the column's own scale. The lines
 * grow in, column by column; the ratios hold still, as they are the result.
 */
export function CompeteChart({ hero }: { hero: CompeteHero }) {
    const reveal = useReveal<HTMLElement>();
    const { t, i18n } = useLingui();
    const players = formatList(i18n.locale, [...hero.rivals, ...hero.references]);
    const { clip } = hero;
    return (
        // The context lives in docs/compete.md; screen readers still get the clip.
        <figure aria-label={t`Playing the same ${clip} video as ${players}`} className="w-full" {...reveal}>
            <ul className="grid grid-cols-2 gap-x-6 gap-y-10 sm:gap-x-8 lg:grid-cols-4 lg:gap-x-0">
                {hero.cards.map((card, column) => {
                    const max = Math.max(...card.bars.map((bar) => bar.value));
                    return (
                        <li
                            key={card.metric}
                            className="flex flex-col border-t pt-5 lg:border-t-0 lg:border-l lg:px-8 lg:pt-0 lg:first:border-l-0 lg:first:ps-0 lg:last:pe-0"
                        >
                            <span className="text-muted-foreground text-xs font-medium tracking-wider uppercase">
                                {i18n._(metricLabels[card.metric]!)}
                            </span>
                            <span
                                className={cn(
                                    "mt-3 text-5xl font-semibold tracking-tighter tabular-nums sm:text-6xl lg:text-7xl",
                                    card.better && "text-signal",
                                )}
                            >
                                {card.ratio}
                            </span>
                            <span className="text-muted-foreground mt-2 text-sm">
                                {card.better ? (
                                    <Trans>less than {card.rival}</Trans>
                                ) : (
                                    <Trans>more than {card.rival}</Trans>
                                )}
                            </span>
                            <ul className="mt-6 flex flex-col gap-3 text-xs">
                                {card.bars.map((bar, row) => (
                                    <li key={bar.player} className="flex flex-col gap-1.5">
                                        <span
                                            className={cn(
                                                "flex justify-between gap-2",
                                                !bar.flow && "text-muted-foreground",
                                            )}
                                        >
                                            <span className={cn(bar.flow && "font-medium")}>
                                                {bar.player}
                                                {bar.reference && (
                                                    <span className="text-muted-foreground/70">
                                                        {" "}
                                                        <Trans>(reference)</Trans>
                                                    </span>
                                                )}
                                            </span>
                                            <span className="tabular-nums">{bar.text}</span>
                                        </span>
                                        <span aria-hidden="true" className="bg-border h-1 overflow-hidden rounded-full">
                                            <span
                                                className={cn(
                                                    "reveal:animate-reveal-grow-x block h-full origin-left rounded-full",
                                                    bar.flow
                                                        ? "bg-signal"
                                                        : bar.reference
                                                          ? "bg-muted-foreground/30"
                                                          : "bg-muted-foreground/60",
                                                )}
                                                style={{
                                                    width: max > 0 ? `${(bar.value / max) * 100}%` : 0,
                                                    animationDelay: `${column * 80 + row * 50}ms`,
                                                }}
                                            />
                                        </span>
                                    </li>
                                ))}
                            </ul>
                        </li>
                    );
                })}
            </ul>
        </figure>
    );
}
