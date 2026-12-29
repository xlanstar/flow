import { expect, test } from "bun:test";

import { competeHero } from "./compete-hero";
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

const run = (baseline: string, results: CompeteRun["results"]): CompeteRun => ({
    baseline,
    commit: "abc",
    dirty: false,
    date: "2026-11-02T00:00:00Z",
    chip: "Apple M4 Max",
    model: "Mac16,6",
    macOS: "27.2 (26B118)",
    xcode: "Xcode 27.0",
    swift: "Swift 6.4",
    players: { flow: "1.0.0", iina: "1.5.0", mpv: "0.41.0", "quicktime-player": "10.5" },
    display: "Color LCD 1512 x 982 @ 120.00Hz",
    results,
});

test("heaviest clip, ratio against IINA", () => {
    const hero = competeHero(
        new Map([
            [
                "m4-max",
                [
                    run("m4-max", [
                        result("flow-1080p-h264-30p", "total.powerMilliwatts", 1),
                        result("flow-4k-hevc10-60p", "total.powerMilliwatts", 15),
                        result("iina-4k-hevc10-60p", "total.powerMilliwatts", 69),
                        result("mpv-4k-hevc10-60p", "total.powerMilliwatts", 97),
                        // Closer to Flow than IINA, but only a reference.
                        result("quicktime-player-4k-hevc10-60p", "total.powerMilliwatts", 12),
                        result("flow-4k-hevc10-60p", "total.gpuPercentX100", 500),
                        result("flow-4k-hevc10-60p", "windowServer.gpuPercentX100", 1000),
                        result("iina-4k-hevc10-60p", "total.gpuPercentX100", 800),
                        result("iina-4k-hevc10-60p", "windowServer.gpuPercentX100", 400),
                        result("mpv-4k-hevc10-60p", "total.gpuPercentX100", 1800),
                        result("flow-4k-hevc10-60p", "player.physFootprintBytes", 1),
                        result("mpv-4k-hevc10-60p", "player.physFootprintBytes", 2),
                        result("flow-4k-hevc10-60p", "total.instructionsPerFrame", 1),
                        result("iina-4k-hevc10-60p", "total.instructionsPerFrame", 2),
                    ]),
                ],
            ],
        ]),
    );
    expect(hero?.clip).toBe("4K HEVC 10-bit HDR10 60p");
    expect(hero?.rivals).toEqual(["IINA", "mpv"]);
    expect(hero?.references).toEqual(["QuickTime Player"]);
    // Memory has no IINA, so no card; instructions per frame stays in docs/compete.md.
    expect(hero?.cards.map((c) => [c.metric, c.ratio, c.rival, c.better])).toEqual([
        ["total.powerMilliwatts", "4.6×", "IINA", true],
        ["total.gpuPercentX100", "1.3×", "IINA", false],
    ]);
    expect(hero?.cards[0]!.bars.map((b) => [b.player, b.flow, b.reference, b.text])).toEqual([
        ["QuickTime Player", false, true, "12 mW"],
        ["Flow", true, false, "15 mW"],
        ["IINA", false, false, "69 mW"],
        ["mpv", false, false, "97 mW"],
    ]);
    // GPU adds WindowServer; mpv has none, so it has no bar.
    expect(hero?.cards[1]!.bars.map((b) => [b.player, b.text])).toEqual([
        ["IINA", "12%"],
        ["Flow", "15%"],
    ]);
});

test("falls back to the first machine; undefined without IINA", () => {
    expect(competeHero(new Map())).toBeUndefined();
    const only = [run("m1", [result("flow-4k-hevc10-60p", "total.powerMilliwatts", 15)])];
    const withPlayer = (name: string) => [run("m1", [...only[0]!.results, result(name, "total.powerMilliwatts", 30)])];
    expect(competeHero(new Map([["m1", only]]))).toBeUndefined();
    expect(competeHero(new Map([["m1", withPlayer("mpv-4k-hevc10-60p")]]))).toBeUndefined();
    expect(competeHero(new Map([["m1", withPlayer("iina-4k-hevc10-60p")]]))?.cards[0]?.ratio).toBe("2.0×");
});
