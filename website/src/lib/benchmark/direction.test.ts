import { describe, expect, test } from "bun:test";

import { changeTone, type Direction, metricDirection } from "./direction";

describe("metricDirection", () => {
    test.each([
        ["totalCPUPercentX100", "lower"],
        ["threads.Flow.Render.cpuPercentX100", "lower"],
        ["physFootprintBytes", "lower"],
        ["startup.loadToFirstFrameMicroseconds", "lower"],
        ["framesDropped", "lower"],
        ["counters.gpuCopy", "lower"],
        ["Time(wallclock)", "lower"],
        ["Malloc(total)", "lower"],
        ["executable.sliceBytes", "lower"],
        ["fpsX100", "higher"],
        ["frames", "none"],
        ["vsyncs", "none"],
        ["passCount", "none"],
        ["passCountMismatch", "lower"],
        ["environment.displayAsleep", "none"],
        ["executable.__PAGEZERO.bytes", "none"],
        ["performanceCorePercent", "none"],
        ["processes.VTDecoderXPCService.performanceCorePercent", "none"],
        ["total.instructionsPerFrame", "lower"],
    ] satisfies [string, Direction][])("%s → %s", (metric, expected) => {
        expect(metricDirection(metric)).toBe(expected);
    });
});

describe("changeTone", () => {
    test("follows the direction", () => {
        expect(changeTone("totalCPUPercentX100", 500, 400)).toBe("better");
        expect(changeTone("totalCPUPercentX100", 400, 500)).toBe("worse");
        expect(changeTone("fpsX100", 5000, 6000)).toBe("better");
        expect(changeTone("fpsX100", 6000, 5000)).toBe("worse");
    });

    test("neutral without a direction, within noise or missing", () => {
        expect(changeTone("frames", 100, 200)).toBe("neutral");
        expect(changeTone("totalCPUPercentX100", 1000, 1005)).toBe("neutral");
        expect(changeTone("totalCPUPercentX100", undefined, 500)).toBe("neutral");
    });

    test("any change from zero counts", () => {
        expect(changeTone("counters.gpuCopy", 0, 1)).toBe("worse");
    });
});
