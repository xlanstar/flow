const sparkWidth = 72;
const sparkHeight = 20;

/**
 * Values over the shown runs, from the first present one; decorative, since the cell states the value and change in
 * text. The height spans at least `minSpan` of the value, so noise does not fill it; `step` holds each value until the
 * next run, for deterministic metrics.
 */
export function Sparkline({
    values,
    minSpan = 0.05,
    step = false,
}: {
    values: readonly (number | null)[];
    minSpan?: number;
    step?: boolean;
}) {
    const present = values.flatMap((value, x) => (value === null ? [] : [{ x, value }]));
    const first = present[0]?.x ?? 0;
    const last = present.at(-1);
    const low = Math.min(...present.map((p) => p.value));
    const high = Math.max(...present.map((p) => p.value));
    // A constant series sits in the middle.
    const span = Math.max(high - low, Math.abs(high) * minSpan);
    const min = (low + high - span) / 2;
    const px = (x: number) =>
        last && last.x > first ? ((x - first) / (last.x - first)) * (sparkWidth - 4) + 2 : sparkWidth / 2;
    const py = (value: number) =>
        span === 0 ? sparkHeight / 2 : sparkHeight - 2 - ((value - min) / span) * (sparkHeight - 4);
    const points = present.flatMap((p, i) => {
        const point = `${px(p.x)},${py(p.value)}`;
        const before = present[i - 1];
        return step && before ? [`${px(p.x)},${py(before.value)}`, point] : [point];
    });
    return (
        <svg aria-hidden="true" width={sparkWidth} height={sparkHeight} className="shrink-0 overflow-visible">
            <polyline
                points={points.join(" ")}
                fill="none"
                stroke="var(--color-signal)"
                strokeWidth="1.25"
                strokeLinejoin="round"
            />
            {last && <circle cx={px(last.x)} cy={py(last.value)} r="2" fill="var(--color-signal)" />}
        </svg>
    );
}
