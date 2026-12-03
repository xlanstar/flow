import { cn } from "cn";
import { ArrowDownIcon, ArrowUpIcon } from "lucide-react";

import { changeTone, directionLabels, metricDirection, type Tone } from "@/lib/benchmark/direction";
import { formatChange, relativeChange } from "@/lib/benchmark/format";

const toneClasses: Record<Tone, string> = {
    better: "text-success-foreground",
    worse: "text-destructive-foreground",
    neutral: "text-muted-foreground",
};

const toneLabels: Record<Tone, string> = { better: "，變好", worse: "，變差", neutral: "" };

/** Change from the previous run; colored by the metric's direction, with an arrow so color is not the only cue. */
export function ChangeIndicator({
    metric,
    previous,
    current,
    className,
}: {
    metric: string;
    previous: number | null | undefined;
    current: number | null | undefined;
    className?: string;
}) {
    const tone = changeTone(metric, previous, current);
    const up = previous != null && current != null && current > previous;
    const down = previous != null && current != null && current < previous;
    const Arrow = up ? ArrowUpIcon : down ? ArrowDownIcon : undefined;
    return (
        <span
            className={cn("inline-flex items-center gap-0.5 tabular-nums", toneClasses[tone], className)}
            title={`相對前一次；${directionLabels[metricDirection(metric)]}`}
        >
            {Arrow && <Arrow aria-hidden="true" className="size-3" />}
            {formatChange(relativeChange(previous, current))}
            {toneLabels[tone] && <span className="sr-only">{toneLabels[tone]}</span>}
        </span>
    );
}
