import { expect, test } from "bun:test";

import { environmentChanges, shortSwift, shortXcode } from "./environment";
import { resultKey, type Run } from "./schema";
import { buildSeriesFile } from "./series";

const run = (date: string, results: Run["results"], macOS = "27.2 (26B118)"): Run => ({
    baseline: "m4-max",
    commit: date,
    dirty: false,
    date,
    chip: "Apple M4 Max",
    model: "Mac16,6",
    macOS,
    xcode: "Xcode 27.0 Build version 27A5228h",
    swift: "swift-driver version: 1.168.5 Apple Swift version 6.4 (swiftlang-6.4.0.27.1 clang-2100.3.27.1)",
    results,
});

const result = (name: string, metric: string, p50: number) => ({
    target: "Micro",
    test: name,
    metric,
    samples: 10,
    p25: p50 - 1,
    p50,
    p75: p50 + 1,
    p90: p50 + 2,
    p99: p50 + 3,
});

test("columns are aligned to runs, null when missing", () => {
    const file = buildSeriesFile(
        [
            run("2026-01-01T00:00:00Z", [result("a", "Instructions", 10)]),
            run("2026-01-02T00:00:00Z", [result("b", "Instructions", 5)]),
        ],
        "Micro",
        new Map([[resultKey({ target: "Micro", test: "b", metric: "Instructions" }), 7]]),
    );
    expect(file.runs).toHaveLength(2);
    expect(file.series.map((s) => [s.test, s.p50, s.threshold])).toEqual([
        ["a", [10, null], undefined],
        ["b", [null, 5], 7],
    ]);
});

test("environment changes name the new values", () => {
    const runs = [run("1", [], "27.2 (26B118)"), run("2", [], "27.2 (26B118)"), run("3", [], "27.3 (26C5)")];
    expect(environmentChanges(runs)).toEqual([{ index: 2, label: "macOS 27.3 (26C5)" }]);
});

test("short toolchain names", () => {
    expect(shortXcode("Xcode 27.0 Build version 27A5228h")).toBe("Xcode 27.0 (27A5228h)");
    expect(shortSwift("swift-driver version: 1.168.5 Apple Swift version 6.4 (swiftlang-6.4.0.27.1)")).toBe(
        "Swift 6.4",
    );
});
