import { TriangleAlertIcon } from "lucide-react";

import { Tooltip, TooltipPopup, TooltipTrigger } from "@/components/ui/tooltip";
import { type Flags, isFlagged, regressionWindow } from "@/lib/benchmark/flags";
import { formatChange, formatValue } from "@/lib/benchmark/format";
import type { Series } from "@/lib/benchmark/series";

/** Why `flags` need attention, one reason per line. */
export function flagReasons(series: Series, latestP90: number | null, flags: Flags): string[] {
    const reasons: string[] = [];
    if (flags.overThreshold) {
        reasons.push(
            `p90 ${formatValue(series.metric, latestP90)} 超過門檻 ${formatValue(series.metric, series.threshold)}`,
        );
    }
    if (flags.regression !== undefined) {
        reasons.push(
            Number.isFinite(flags.regression)
                ? `比前 ${regressionWindow} 次都差：${formatChange(flags.regression)}（對中位數）`
                : `比前 ${regressionWindow} 次都差（原為 0）`,
        );
    }
    return reasons;
}

/**
 * A warning icon before a value that needs attention, with the reasons in a tooltip; nothing otherwise. Needs a
 * `TooltipProvider` above. It sits above content stretched over a table row, so hover and focus reach it.
 */
export function FlagMarker({ series, latestP90, flags }: { series: Series; latestP90: number | null; flags: Flags }) {
    if (!isFlagged(flags)) return null;
    const reasons = flagReasons(series, latestP90, flags);
    return (
        <Tooltip>
            <TooltipTrigger
                aria-label={reasons.join("；")}
                className="text-destructive-foreground focus-visible:ring-ring relative z-10 rounded-sm outline-none focus-visible:ring-2"
            >
                <TriangleAlertIcon aria-hidden="true" className="size-3.5" />
            </TooltipTrigger>
            <TooltipPopup className="flex-col">
                {reasons.map((reason) => (
                    <span key={reason}>{reason}</span>
                ))}
            </TooltipPopup>
        </Tooltip>
    );
}
