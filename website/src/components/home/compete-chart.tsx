import { cn } from "cn";

import type { CompeteHero } from "@/lib/benchmark/compete-hero";

import { useReveal } from "./reveal";

/**
 * One column per metric: the ratio to the closest rival, then a line per player on the column's own scale. The lines
 * grow in, column by column; the ratios hold still, as they are the result.
 */
export function CompeteChart({ hero }: { hero: CompeteHero }) {
    const reveal = useReveal<HTMLElement>();
    return (
        // The context lives in docs/compete.md; screen readers still get the clip.
        <figure
            aria-label={`與 ${[...hero.rivals, ...hero.references].join("、")} 播放同一支 ${hero.clip}`}
            className="w-full"
            {...reveal}
        >
            <ul className="grid grid-cols-2 gap-x-6 gap-y-10 sm:gap-x-8 lg:grid-cols-4 lg:gap-x-0">
                {hero.cards.map((card, column) => {
                    const max = Math.max(...card.bars.map((bar) => bar.value));
                    return (
                        <li
                            key={card.label}
                            className="flex flex-col border-t pt-5 lg:border-t-0 lg:border-l lg:px-8 lg:pt-0 lg:first:border-l-0 lg:first:ps-0 lg:last:pe-0"
                        >
                            <span className="text-muted-foreground text-xs font-medium tracking-wider uppercase">
                                {card.label}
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
                                比 {card.rival} {card.better ? "低" : "高"}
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
                                                    <span className="text-muted-foreground/70">（參考）</span>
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
