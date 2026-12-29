// Units follow the metric name (docs/benchmark.md#metrics); History stores base units.

interface Unit {
    /** Divisor from the raw value. */
    scale: number;
    suffix: string;
}

const time = (base: "ns" | "μs", max: "ms" | "s"): Unit[] => {
    const units: Unit[] =
        base === "ns"
            ? [
                  { scale: 1, suffix: " ns" },
                  { scale: 1e3, suffix: " μs" },
              ]
            : [{ scale: 1, suffix: " μs" }];
    const ms = base === "ns" ? 1e6 : 1e3;
    units.push({ scale: ms, suffix: " ms" });
    if (max === "s") units.push({ scale: ms * 1e3, suffix: " s" });
    return units;
};

const milliseconds: Unit[] = [
    { scale: 1, suffix: " ms" },
    { scale: 1e3, suffix: " s" },
];

const bytes: Unit[] = [
    { scale: 1, suffix: " B" },
    { scale: 1024, suffix: " KiB" },
    { scale: 1024 ** 2, suffix: " MiB" },
    { scale: 1024 ** 3, suffix: " GiB" },
];

const power: Unit[] = [
    { scale: 1, suffix: " mW" },
    { scale: 1e3, suffix: " W" },
];

type Kind =
    | { type: "units"; units: Unit[] }
    | { type: "x100"; suffix: string }
    | { type: "percent" }
    | { type: "count" };

export function metricKind(metric: string): Kind {
    if (metric.startsWith("Time(")) return { type: "units", units: time("ns", "s") };
    if (metric.endsWith("X100")) {
        const lower = metric.toLowerCase();
        if (lower.includes("percent")) return { type: "x100", suffix: "%" };
        if (lower.includes("fps")) return { type: "x100", suffix: " fps" };
        if (metric.includes("PerSecond")) return { type: "x100", suffix: "/s" };
        return { type: "x100", suffix: "" };
    }
    if (metric.endsWith("Percent")) return { type: "percent" };
    if (metric.includes("Bytes") || metric.endsWith(".bytes")) return { type: "units", units: bytes };
    if (metric.includes("Microseconds")) return { type: "units", units: time("μs", "s") };
    if (metric.includes("Nanoseconds")) return { type: "units", units: time("ns", "ms") };
    if (metric.includes("Milliseconds")) return { type: "units", units: milliseconds };
    if (metric.includes("Milliwatts")) return { type: "units", units: power };
    return { type: "count" };
}

const fixedFormat = new Intl.NumberFormat("en-US", { maximumFractionDigits: 2 });
const formats = new Map<number, { number: Intl.NumberFormat; compact: Intl.NumberFormat }>();

function significant(digits: number) {
    let format = formats.get(digits);
    if (!format) {
        format = {
            number: new Intl.NumberFormat("en-US", { maximumSignificantDigits: digits }),
            compact: new Intl.NumberFormat("en-US", { notation: "compact", maximumSignificantDigits: digits }),
        };
        formats.set(digits, format);
    }
    return format;
}

/** A raw History value of `metric`, with its unit; `digits` significant digits where scaled. */
export function formatValue(metric: string, value: number | null | undefined, digits = 3): string {
    if (value === null || value === undefined || !Number.isFinite(value)) return "—";
    const { number: numberFormat, compact: compactFormat } = significant(digits);
    const kind = metricKind(metric);
    switch (kind.type) {
        case "units": {
            const abs = Math.abs(value);
            let unit = kind.units[0]!;
            for (const candidate of kind.units) if (abs >= candidate.scale) unit = candidate;
            return `${numberFormat.format(value / unit.scale)}${unit.suffix}`;
        }
        case "x100":
            return `${fixedFormat.format(value / 100)}${kind.suffix}`;
        case "percent":
            return `${fixedFormat.format(value)}%`;
        case "count":
            return Math.abs(value) < 1000 ? fixedFormat.format(value) : compactFormat.format(value);
    }
}

const counts: Unit[] = [
    { scale: 1, suffix: "" },
    { scale: 1e3, suffix: " K" },
    { scale: 1e6, suffix: " M" },
    { scale: 1e9, suffix: " G" },
];

const fractionFormats = [0, 1, 2].map(
    (digits) => new Intl.NumberFormat("en-US", { maximumFractionDigits: digits }),
) as [Intl.NumberFormat, Intl.NumberFormat, Intl.NumberFormat];

/** About three significant digits, without a compact suffix. */
function formatScaled(value: number): string {
    const abs = Math.abs(value);
    return fractionFormats[abs >= 100 ? 0 : abs >= 10 ? 1 : 2].format(value);
}

/**
 * Raw History values of `metric` in one unit, picked by the smallest, so a row of a table compares like with like
 * (`1,215 MiB` beside `273 MiB`, not `1.19 GiB`).
 */
export function formatValues(metric: string, values: readonly (number | null | undefined)[]): string[] {
    const kind = metricKind(metric);
    let units: Unit[];
    switch (kind.type) {
        case "units":
            units = kind.units;
            break;
        case "x100":
            units = [{ scale: 100, suffix: kind.suffix }];
            break;
        case "percent":
            units = [{ scale: 1, suffix: "%" }];
            break;
        case "count":
            units = counts;
    }
    const finite = values.filter((value): value is number => typeof value === "number" && Number.isFinite(value));
    const smallest = Math.min(...finite.map(Math.abs).filter((abs) => abs > 0));
    let unit = units[0]!;
    for (const candidate of units) if (smallest >= candidate.scale) unit = candidate;
    return values.map((value) =>
        typeof value === "number" && Number.isFinite(value) ? `${formatScaled(value / unit.scale)}${unit.suffix}` : "—",
    );
}

/** Relative change from `previous`; `undefined` when it cannot be computed. */
export function relativeChange(
    previous: number | null | undefined,
    current: number | null | undefined,
): number | undefined {
    if (previous === null || previous === undefined || current === null || current === undefined) return undefined;
    if (previous === current) return 0;
    if (previous === 0) return undefined;
    return (current - previous) / Math.abs(previous);
}

const percentFormat = new Intl.NumberFormat("en-US", {
    style: "percent",
    maximumFractionDigits: 1,
    signDisplay: "exceptZero",
});

export function formatChange(change: number | undefined): string {
    return change === undefined ? "—" : percentFormat.format(change);
}

/** A difference of `metric` with its sign, e.g. `+12 KiB`. */
export function formatDelta(metric: string, delta: number): string {
    return `${delta > 0 ? "+" : ""}${formatValue(metric, delta)}`;
}
