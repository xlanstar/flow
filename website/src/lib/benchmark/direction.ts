// Which way a metric should move (docs/benchmark.md#metrics). Most metrics are costs, so new ones default to lower.
import type { MessageDescriptor } from "@lingui/core";
import { msg } from "@lingui/core/macro";

export type Direction = "lower" | "higher" | "none";

export const directionLabels: Record<Direction, MessageDescriptor> = {
    lower: msg`Lower is better`,
    higher: msg`Higher is better`,
    none: msg`Neither way is better`,
};

/** Checked in order; the first match wins. */
const rules: [RegExp, Direction][] = [
    // Measurement validity, structure and workload size: a change matters, but neither way is better.
    [/^environment\./, "none"],
    [/^(frames|vsyncs|passCount)$/, "none"],
    [/^executable\.__PAGEZERO\./, "none"],
    // Explains CPU% (docs/benchmark.md#cpu); neither way is better.
    [/(^|\.)performanceCorePercent$/, "none"],
    // Throughput: more frames per second is better.
    [/^fps/, "higher"],
];

export function metricDirection(metric: string): Direction {
    return rules.find(([pattern]) => pattern.test(metric))?.[1] ?? "lower";
}

/** Relative changes below this are measurement noise and stay neutral. */
export const noiseBand = 0.01;

export type Tone = "better" | "worse" | "neutral";

/** Whether `current` improved on `previous`; a change from 0 counts at any size. */
export function changeTone(
    metric: string,
    previous: number | null | undefined,
    current: number | null | undefined,
): Tone {
    if (previous === null || previous === undefined || current === null || current === undefined) return "neutral";
    const direction = metricDirection(metric);
    if (direction === "none" || previous === current) return "neutral";
    if (previous !== 0 && Math.abs((current - previous) / previous) < noiseBand) return "neutral";
    return current < previous === (direction === "lower") ? "better" : "worse";
}
