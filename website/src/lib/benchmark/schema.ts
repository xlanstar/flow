import * as v from "valibot";

// looseObject: bench.sh may add fields later.
const ResultSchema = v.looseObject({
    target: v.string(),
    test: v.string(),
    metric: v.string(),
    samples: v.number(),
    p25: v.number(),
    p50: v.number(),
    p75: v.number(),
    p90: v.number(),
    p99: v.number(),
});

const RunSchema = v.looseObject({
    baseline: v.string(),
    commit: v.string(),
    dirty: v.boolean(),
    date: v.pipe(v.string(), v.isoTimestamp()),
    chip: v.string(),
    model: v.string(),
    macOS: v.string(),
    xcode: v.string(),
    swift: v.string(),
    results: v.array(ResultSchema),
});

/** `History/Compete/<baseline>.jsonl`: one `scripts/bench.sh compete --record`. */
const CompeteRunSchema = v.looseObject({
    ...RunSchema.entries,
    /** Versions keyed by scenario prefix; players not installed are absent. */
    players: v.record(v.string(), v.string()),
    /** Main display, e.g. `Color LCD 1512 x 982 @ 120.00Hz`. */
    display: v.string(),
});

/** `History/Launch/<baseline>.jsonl`: one `scripts/bench.sh launch --record`. */
const LaunchRunSchema = v.looseObject({
    ...RunSchema.entries,
    /** Main display, e.g. `Color LCD 1512 x 982 @ 120.00Hz`. */
    display: v.string(),
});

export type Result = v.InferOutput<typeof ResultSchema>;
export type Run = v.InferOutput<typeof RunSchema>;
export type CompeteRun = v.InferOutput<typeof CompeteRunSchema>;
export type LaunchRun = v.InferOutput<typeof LaunchRunSchema>;

/** Identifies a metric across runs and in threshold maps. */
export function resultKey({ target, test, metric }: Pick<Result, "target" | "test" | "metric">): string {
    return `${target}\u0000${test}\u0000${metric}`;
}

export const targets = ["Micro", "Playback", "Size"] as const;
export type Target = (typeof targets)[number];

/** Parses a `History/<baseline>.jsonl`, sorted by date; errors name `<file>:<line>`. */
export function parseHistory(text: string, file: string): Run[] {
    return parseJsonl(text, file, RunSchema);
}

/** Parses a `History/Compete/<baseline>.jsonl`, sorted by date; errors name `<file>:<line>`. */
export function parseCompeteHistory(text: string, file: string): CompeteRun[] {
    return parseJsonl(text, file, CompeteRunSchema);
}

/** Parses a `History/Launch/<baseline>.jsonl`, sorted by date; errors name `<file>:<line>`. */
export function parseLaunchHistory(text: string, file: string): LaunchRun[] {
    return parseJsonl(text, file, LaunchRunSchema);
}

function parseJsonl<T extends { date: string }>(text: string, file: string, schema: v.GenericSchema<unknown, T>): T[] {
    const runs: T[] = [];
    text.split("\n").forEach((line, index) => {
        if (!line.trim()) return;
        let json: unknown;
        try {
            json = JSON.parse(line);
        } catch (error) {
            throw new Error(`${file}:${index + 1}: ${(error as Error).message}`, { cause: error });
        }
        const parsed = v.safeParse(schema, json);
        if (!parsed.success) {
            const issues = parsed.issues.map((issue) => `${v.getDotPath(issue) ?? "(root)"}: ${issue.message}`);
            throw new Error(`${file}:${index + 1}: ${issues.join("; ")}`);
        }
        runs.push(parsed.output);
    });
    return runs.sort((a, b) => a.date.localeCompare(b.date));
}
