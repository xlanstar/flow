import { describe, expect, test } from "bun:test";

import { splitCompeteTest, summarizeCompete } from "./compete";
import type { CompeteRun } from "./schema";

const result = (name: string, metric: string, p50: number) => ({
    target: "Compete",
    test: name,
    metric,
    samples: 3,
    p25: p50 - 1,
    p50,
    p75: p50 + 1,
    p90: p50 + 1,
    p99: p50 + 1,
});

const run = (date: string, results: CompeteRun["results"]): CompeteRun => ({
    baseline: "m4-max",
    commit: "abc",
    dirty: false,
    date,
    chip: "Apple M4 Max",
    model: "Mac16,6",
    macOS: "27.2",
    xcode: "Xcode 27.0",
    swift: "Swift 6.4",
    players: { flow: "1.0.0", iina: "1.5.0", mpv: "0.41.0" },
    display: "Color LCD 1512 x 982 @ 120.00Hz",
    results,
});

test("splitCompeteTest", () => {
    expect(splitCompeteTest("flow-4k-hevc10-60p")).toEqual({ player: "flow", clip: "4k-hevc10-60p" });
    expect(splitCompeteTest("quicktime-player-4k-hevc10-60p")).toEqual({
        player: "quicktime-player",
        clip: "4k-hevc10-60p",
    });
    expect(splitCompeteTest("flow")).toBeUndefined();
    expect(splitCompeteTest("flow-")).toBeUndefined();
    expect(splitCompeteTest("-x")).toBeUndefined();
});

describe("summarizeCompete", () => {
    test("latest record, by clip and player", () => {
        const summary = summarizeCompete([
            run("2026-11-01T00:00:00Z", [result("flow-1080p-h264-30p", "total.cpuPercentX100", 900)]),
            run("2026-11-02T00:00:00Z", [
                result("mpv-1080p-h264-30p", "total.cpuPercentX100", 300),
                result("flow-1080p-h264-30p", "total.cpuPercentX100", 200),
                result("flow-1080p-h264-30p", "player.physFootprintBytes", 1),
                result("flow-4k-hevc10-60p", "total.cpuPercentX100", 400),
            ]),
        ]);
        expect(summary?.clips.map((c) => c.clip)).toEqual(["4k-hevc10-60p", "1080p-h264-30p"]);
        const clip = summary!.clips[1]!;
        expect(clip.metrics.map((m) => m.metric)).toEqual(["total.cpuPercentX100", "player.physFootprintBytes"]);
        expect(clip.metrics[0]!.values.mpv?.p50).toBe(300);
        // IINA has a version but no results: it was skipped.
        expect(summary!.players.map((p) => [p.id, p.version])).toEqual([
            ["flow", "1.0.0"],
            ["iina", undefined],
            ["mpv", "0.41.0"],
            ["vlc", undefined],
            ["quicktime-player", undefined],
        ]);
        expect(summary!.players.filter((p) => p.reference).map((p) => p.id)).toEqual(["quicktime-player"]);
    });

    test("no records", () => {
        expect(summarizeCompete([])).toBeUndefined();
    });
});
