import type { I18n } from "@lingui/core";
import { msg } from "@lingui/core/macro";
import { useLingui } from "@lingui/react/macro";
import { TriangleAlertIcon } from "lucide-react";

import { Tooltip, TooltipPopup, TooltipTrigger } from "@/components/ui/tooltip";
import { type Flags, isFlagged, regressionWindow } from "@/lib/benchmark/flags";
import { formatChange, formatValue } from "@/lib/benchmark/format";
import type { Series } from "@/lib/benchmark/series";

/** Why `flags` need attention, one reason per line. */
export function flagReasons(i18n: I18n, series: Series, latestP90: number | null, flags: Flags): string[] {
    const reasons: string[] = [];
    if (flags.overThreshold) {
        const p90 = formatValue(series.metric, latestP90);
        const threshold = formatValue(series.metric, series.threshold);
        reasons.push(i18n._(msg`p90 ${p90} is over the threshold ${threshold}`));
    }
    if (flags.regression !== undefined) {
        const change = formatChange(flags.regression);
        reasons.push(
            i18n._(
                Number.isFinite(flags.regression)
                    ? msg`Worse than each of the last ${regressionWindow} runs: ${change} from their median`
                    : msg`Worse than each of the last ${regressionWindow} runs, which were 0`,
            ),
        );
    }
    return reasons;
}

/**
 * A warning icon before a value that needs attention, with the reasons in a tooltip; nothing otherwise. Needs a
 * `TooltipProvider` above. It sits above content stretched over a table row, so hover and focus reach it.
 */
export function FlagMarker({ series, latestP90, flags }: { series: Series; latestP90: number | null; flags: Flags }) {
    const { i18n } = useLingui();
    if (!isFlagged(flags)) return null;
    const reasons = flagReasons(i18n, series, latestP90, flags);
    return (
        <Tooltip>
            <TooltipTrigger
                aria-label={reasons.join("; ")}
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
