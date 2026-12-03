import { expect, test } from "bun:test";

import type { Run } from "./schema";
import { summarize } from "./summary";

const run = (date: string, results: Run["results"]): Run => ({
    baseline: "m4-max",
    commit: date,
    dirty: false,
    date,
    chip: "Apple M4 Max",
    model: "Mac16,6",
    macOS: "27.2 (26B118)",
    xcode: "Xcode 27.0 Build version 27A5228h",
    swift: "swift-driver version: 1.168.5 Apple Swift version 6.4 (swiftlang-6.4.0.27.1 clang-2100.3.27.1)",
    results,
});

const result = (target: string, name: string, metric: string, p50: number) => ({
    target,
    test: name,
    metric,
    samples: 10,
    p25: p50,
    p50,
    p75: p50,
    p90: p50,
    p99: p50,
});

const firstFrame = (p50: number) => result("Launch", "cold", "firstFrameMicroseconds", p50);

test("Launch highlights read launch records, not the machine's environment", () => {
    const history = run("2026-01-03T00:00:00Z", [result("Size", "Flow", "totalBytes", 100)]);
    const launch = [run("2026-01-01T00:00:00Z", [firstFrame(300)]), run("2026-01-02T00:00:00Z", [firstFrame(250)])];
    const [machine] = summarize(new Map([["m4-max", [history]]]), new Map(), new Map([["m4-max", launch]]));
    const highlight = machine!.highlights.find((h) => h.target === "Launch");
    expect(highlight).toMatchObject({ p50: 250, previous: 300 });
    expect(machine!.date).toBe(history.date);
    expect(machine!.targets).toEqual(["Size"]);
});

test("Launch highlights are empty without launch records", () => {
    const [machine] = summarize(new Map([["m4-max", [run("2026-01-01T00:00:00Z", [])]]]), new Map());
    expect(machine!.highlights.find((h) => h.target === "Launch")?.p50).toBeUndefined();
});
