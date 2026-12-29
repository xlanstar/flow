// Toolchain and machine of a run, which can shift results.
import type { SeriesRun } from "./series";

/** `Xcode 27.0 Build version 27A5228h` → `Xcode 27.0 (27A5228h)`. */
export function shortXcode(xcode: string): string {
    const match = /^(Xcode \S+) Build version (\S+)/.exec(xcode);
    return match ? `${match[1]} (${match[2]})` : xcode;
}

/** `swift-driver version: … Apple Swift version 6.4 (…)` → `Swift 6.4`. */
export function shortSwift(swift: string): string {
    const match = /Swift version (\S+)/.exec(swift);
    return match ? `Swift ${match[1]}` : swift;
}

const environmentFields: [keyof SeriesRun, (run: SeriesRun) => string][] = [
    ["macOS", (run) => `macOS ${run.macOS}`],
    ["xcode", (run) => shortXcode(run.xcode)],
    ["swift", (run) => shortSwift(run.swift)],
    ["model", (run) => run.model],
];

/** Toolchain or machine changes between consecutive runs, which can shift results; labels name the new values. */
export function environmentChanges(runs: readonly SeriesRun[]): { index: number; label: string }[] {
    const out: { index: number; label: string }[] = [];
    for (let index = 1; index < runs.length; index++) {
        const before = runs[index - 1]!;
        const after = runs[index]!;
        const changed = environmentFields
            .filter(([key]) => before[key] !== after[key])
            .map(([, label]) => label(after));
        if (changed.length > 0) out.push({ index, label: changed.join(", ") });
    }
    return out;
}
