import type { MessageDescriptor } from "@lingui/core";
import { msg } from "@lingui/core/macro";
import { Trans, useLingui } from "@lingui/react/macro";
import { Link } from "@tanstack/react-router";
import { cn } from "cn";
import { slug } from "github-slugger";
import { type KeyboardEvent, useRef, useState } from "react";

import { Tooltip, TooltipPopup, TooltipProvider, TooltipTrigger } from "@/components/ui/tooltip";
import type { Requirement, RequirementGroup } from "@/lib/requirements";

import { useReveal } from "./reveal";

/**
 * One row per group and one bar per requirement, ordered done, not done, unplanned: solid when done, outline when not,
 * dashed outline when unplanned; each names its requirement on hover and focus. Rows share a start line so bar lengths
 * compare across groups; bars wrap instead of overflowing. Done bars fill in from the outline, row by row.
 */
export function Progress({ groups }: { groups: RequirementGroup[] }) {
    const reveal = useReveal<HTMLUListElement>();
    return (
        <TooltipProvider delay={100}>
            <ul className="flex flex-col gap-5 sm:gap-3" {...reveal}>
                {groups.map((group, row) => (
                    <Group key={group.code} group={group} row={row} />
                ))}
            </ul>
        </TooltipProvider>
    );
}

/** Arrow keys move between bars, so a group is one tab stop instead of one per requirement. */
function Group({ group, row }: { group: RequirementGroup; row: number }) {
    const { t, i18n } = useLingui();
    const [active, setActive] = useState(0);
    const bars = useRef<(HTMLElement | null)[]>([]);
    const { name } = group;
    const hash = slug(group.heading);
    const items = group.items.toSorted((a, b) => rank(a) - rank(b));

    const onKeyDown = (event: KeyboardEvent) => {
        const last = items.length - 1;
        const next = {
            ArrowRight: Math.min(active + 1, last),
            ArrowDown: Math.min(active + 1, last),
            ArrowLeft: Math.max(active - 1, 0),
            ArrowUp: Math.max(active - 1, 0),
            Home: 0,
            End: last,
        }[event.key];
        if (next === undefined) return;
        event.preventDefault();
        setActive(next);
        bars.current[next]?.focus();
    };

    return (
        <li className="grid grid-cols-[1fr_auto] items-center gap-x-4 gap-y-2 sm:grid-cols-[10rem_3rem_1fr]">
            <span className="text-sm font-medium">
                <span className="text-muted-foreground font-mono text-xs">{group.code}</span> {group.name}
            </span>
            <span className="text-muted-foreground font-mono text-xs tabular-nums sm:text-end">
                <span className="sr-only">
                    <Trans>Done</Trans>{" "}
                </span>
                {group.done}/{group.total}
            </span>
            <ul
                aria-label={t`${name} requirements`}
                className="col-span-2 flex min-w-0 flex-wrap gap-x-1.5 gap-y-2 sm:col-span-1 sm:gap-x-2"
            >
                {items.map((item, i) => (
                    <li key={item.id || i} className="flex">
                        <Tooltip>
                            <TooltipTrigger
                                ref={(el: HTMLElement | null) => {
                                    bars.current[i] = el;
                                }}
                                tabIndex={i === active ? 0 : -1}
                                onFocus={() => setActive(i)}
                                onKeyDown={onKeyDown}
                                aria-label={`${[item.id, plain(item.text)].filter(Boolean).join(" ")}: ${i18n._(status(item))}`}
                                className={cn(
                                    // The hit area fills the gaps, so the pointer never falls between bars.
                                    "relative h-6 w-2.5 rounded-full transition-colors before:absolute before:inset-y-0 before:-inset-x-[3px] sm:h-7 sm:w-3 sm:before:-inset-x-1 motion-reduce:transition-none",
                                    item.done
                                        ? "bg-foreground hover:bg-foreground/70 data-popup-open:bg-foreground/70 reveal:animate-reveal-fill"
                                        : "border-foreground/30 hover:border-foreground/70 hover:bg-foreground/10 data-popup-open:border-foreground/70 data-popup-open:bg-foreground/10 border",
                                    item.unplanned && "border-dashed",
                                )}
                                style={item.done ? { animationDelay: `${row * 50 + i * 15}ms` } : undefined}
                                render={<Link to="/docs/$" params={{ _splat: "requirements" }} hash={hash} />}
                            />
                            <TooltipPopup className="max-w-64 flex-col items-start gap-0.5 py-1.5">
                                <span className="text-muted-foreground flex gap-2 font-mono">
                                    {item.id && <span>{item.id}</span>}
                                    <span className={cn(item.done && "text-foreground")}>{i18n._(status(item))}</span>
                                </span>
                                <span>
                                    <Inline text={item.text} />
                                </span>
                            </TooltipPopup>
                        </Tooltip>
                    </li>
                ))}
            </ul>
        </li>
    );
}

function rank(item: Requirement): number {
    if (item.done) return 0;
    return item.unplanned ? 2 : 1;
}

function status(item: Requirement): MessageDescriptor {
    if (item.done) return msg`Done`;
    return item.unplanned ? msg`Not planned yet` : msg`Not done`;
}

function plain(text: string): string {
    return text.replaceAll("`", "");
}

/** Markdown inline code as `<code>`; requirements use no other inline syntax. */
function Inline({ text }: { text: string }) {
    return text.split("`").map((part, i) =>
        i % 2 === 1 ? (
            <code key={i} className="font-mono">
                {part}
            </code>
        ) : (
            part
        ),
    );
}
