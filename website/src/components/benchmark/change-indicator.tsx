import type { MessageDescriptor } from "@lingui/core";
import { msg } from "@lingui/core/macro";
import { useLingui } from "@lingui/react/macro";
import { cn } from "cn";
import { ArrowDownIcon, ArrowUpIcon } from "lucide-react";

import { changeTone, directionLabels, metricDirection, type Tone } from "@/lib/benchmark/direction";
import { formatChange, relativeChange } from "@/lib/benchmark/format";

const toneClasses: Record<Tone, string> = {
    better: "text-success-foreground",
    worse: "text-destructive-foreground",
    neutral: "text-muted-foreground",
};

const toneLabels: Partial<Record<Tone, MessageDescriptor>> = { better: msg`better`, worse: msg`worse` };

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
    const { t, i18n } = useLingui();
    const tone = changeTone(metric, previous, current);
    const toneLabel = toneLabels[tone];
    const direction = i18n._(directionLabels[metricDirection(metric)]);
    const up = previous != null && current != null && current > previous;
    const down = previous != null && current != null && current < previous;
    const Arrow = up ? ArrowUpIcon : down ? ArrowDownIcon : undefined;
    return (
        <span
            className={cn("inline-flex items-center gap-0.5 tabular-nums", toneClasses[tone], className)}
            title={t`From the run before. ${direction}`}
        >
            {Arrow && <Arrow aria-hidden="true" className="size-3" />}
            {formatChange(relativeChange(previous, current))}
            {toneLabel && <span className="sr-only"> ({i18n._(toneLabel)})</span>}
        </span>
    );
}
