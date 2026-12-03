import { describe, expect, test } from "bun:test";

import { regression, seriesAnchor, seriesFlags } from "./flags";
import type { Series } from "./series";

describe("regression", () => {
    test("worse than every run in the window, from their median", () => {
        expect(regression("cpuPercentX100", [100, 104, 102, 110])).toBeCloseTo(110 / 102 - 1);
    });

    test("within the window is noise", () => {
        expect(regression("cpuPercentX100", [100, 120, 102, 110])).toBeUndefined();
    });

    test("only the last runs form the window", () => {
        expect(regression("cpuPercentX100", [500, 100, 100, 100, 100, 100, 110])).toBeCloseTo(0.1);
    });

    test("below the noise band", () => {
        expect(regression("Instructions", [1000, 1000, 1005])).toBeUndefined();
    });

    test("higher is better", () => {
        expect(regression("fpsX100", [6000, 6000, 5000])).toBeCloseTo(-1 / 6);
        expect(regression("fpsX100", [6000, 6000, 7000])).toBeUndefined();
    });

    test("any regression from 0", () => {
        expect(regression("counters.gpuCopy", [0, 0, 1])).toBe(Number.POSITIVE_INFINITY);
    });

    test("needs two earlier values and a latest one", () => {
        expect(regression("cpuPercentX100", [100, 200])).toBeUndefined();
        expect(regression("cpuPercentX100", [100, null, 200])).toBeUndefined();
        expect(regression("cpuPercentX100", [100, 100, null])).toBeUndefined();
    });

    test("no direction", () => {
        expect(regression("frames", [100, 100, 200])).toBeUndefined();
    });
});

describe("seriesFlags", () => {
    const series = (threshold?: number): Series => ({
        test: "play",
        metric: "cpuPercentX100",
        threshold,
        p25: [],
        p50: [100, 100, 130],
        p75: [],
        p90: [110, 110, 140],
        p99: [],
        samples: [],
    });

    test("p90 over the threshold", () => {
        expect(seriesFlags(series(120), [0, 1, 2]).overThreshold).toBe(true);
        expect(seriesFlags(series(150), [0, 1, 2]).overThreshold).toBe(false);
        expect(seriesFlags(series(), [0, 1, 2]).overThreshold).toBe(false);
    });

    test("only the shown runs", () => {
        expect(seriesFlags(series(120), [0, 1]).overThreshold).toBe(false);
        expect(seriesFlags(series(), [0, 1]).regression).toBeUndefined();
        expect(seriesFlags(series(), [0, 1, 2]).regression).toBeCloseTo(0.3);
    });
});

test("seriesAnchor", () => {
    expect(seriesAnchor({ test: "play-2160p60-hevc-hdr10", metric: "Time(totalCPU)" })).toBe(
        "series-play-2160p60-hevc-hdr10-Time-totalCPU-",
    );
});
