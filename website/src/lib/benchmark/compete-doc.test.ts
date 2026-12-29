import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";

import { competeDocPath, competeSection, replaceCompeteSection } from "./compete-doc";
import { loadCompete } from "./load";
import type { CompeteRun } from "./schema";

const result = (name: string, metric: string, p50: number) => ({
    target: "Compete",
    test: name,
    metric,
    samples: 3,
    p25: p50,
    p50,
    p75: p50,
    p90: p50,
    p99: p50,
});

const run: CompeteRun = {
    baseline: "m4-max",
    commit: "0123456789abcdef",
    dirty: false,
    date: "2026-11-02T20:00:00Z",
    chip: "Apple M4 Max",
    model: "Mac16,6",
    macOS: "27.2",
    xcode: "Xcode 27.0",
    swift: "Swift 6.4",
    players: { flow: "1.0.0", mpv: "0.41.0" },
    display: "Color LCD",
    results: [
        result("flow-1080p-h264-30p", "total.cpuPercentX100", 936),
        result("mpv-1080p-h264-30p", "total.cpuPercentX100", 1804),
        // GPU adds WindowServer; mpv has none, so its cell is empty.
        result("flow-1080p-h264-30p", "total.gpuPercentX100", 174),
        result("flow-1080p-h264-30p", "windowServer.gpuPercentX100", 1386),
        result("mpv-1080p-h264-30p", "total.gpuPercentX100", 567),
        result("flow-1080p-h264-30p", "environment.windowPlaced", 1),
    ],
};

describe("competeSection", () => {
    test("environment and a chart of the key metrics per clip", () => {
        expect(competeSection(new Map([["m4-max", [run]]]))).toBe(
            [
                "## m4-max",
                "",
                "- Apple M4 Max (Mac16,6), macOS 27.2",
                "- Flow 1.0.0, IINA not installed, mpv 0.41.0, VLC not installed, QuickTime Player not installed",
                "- Display: Color LCD",
                "- 2026-11-03, commit [`0123456`](https://github.com/xlanstar/flow/commit/0123456789abcdef), [raw records](../Benchmarks/History/Compete/m4-max.jsonl)",
                "",
                "### 1080p H.264 30p",
                "",
                "<!-- chart bar scale=row sort=asc ref=Flow -->",
                "",
                "| Metric                       |  Flow | mpv |",
                "| ---------------------------- | ----: | --: |",
                "| CPU                          | 9.36% | 18% |",
                "| GPU (including WindowServer) | 15.6% |   — |",
            ].join("\n"),
        );
    });

    test("no records", () => {
        expect(competeSection(new Map())).toBe("No records.");
    });
});

test("replaceCompeteSection", () => {
    const doc = "# T\n\n<!-- compete:start -->\nold\n<!-- compete:end -->\n";
    expect(replaceCompeteSection(doc, "new")).toBe("# T\n\n<!-- compete:start -->\n\nnew\n\n<!-- compete:end -->\n");
    expect(() => replaceCompeteSection("# T\n", "new")).toThrow(/needs <!-- compete:start -->/);
});

test("docs/compete.md matches History/Compete/; run `bun run compete-doc`", () => {
    const doc = readFileSync(competeDocPath, "utf8");
    expect(doc).toBe(replaceCompeteSection(doc, competeSection(loadCompete())));
});
