import { describe, expect, test } from "bun:test";

import { formatChange, formatDelta, formatValue, formatValues, relativeChange } from "./format";

describe("formatValue", () => {
    test.each([
        ["Time(wallclock)", 1.878, "1.88 ns"],
        ["Time(wallclock)", 45_855, "45.9 μs"],
        ["Time(totalCPU)", 12_300_000, "12.3 ms"],
        ["Time(wallclock)", 2_500_000_000, "2.5 s"],
        ["totalCPUPercentX100", 412, "4.12%"],
        ["threads.Flow.Render.cpuPercentX100", 50, "0.5%"],
        ["player.gpuPercentX100", 1234, "12.34%"],
        ["performanceCorePercent", 85, "85%"],
        ["gpu.deviceUtilizationPercent", 7, "7%"],
        ["fpsX100", 6000, "60 fps"],
        ["interruptWakeupsPerSecondX100", 12_345, "123.45/s"],
        ["physFootprintBytes", 512, "512 B"],
        ["physFootprintBytes", 1536, "1.5 KiB"],
        ["executable.sliceBytes", 12 * 1024 ** 2, "12 MiB"],
        ["metallibs.Foo.metallib.bytes", 3 * 1024 ** 3, "3 GiB"],
        ["startup.loadToFirstFrameMicroseconds", 850, "850 μs"],
        ["startup.firstFrameMicroseconds", 123_456, "123 ms"],
        ["engineThreadsCPUMicroseconds", 1_500_000, "1.5 s"],
        ["gpuTimeNanosecondsP50", 250_000, "250 μs"],
        ["gpuTimeNanosecondsP95", 2_000_000, "2 ms"],
        ["environment.vtDecoderFirstStartMilliseconds", 19, "19 ms"],
        ["environment.windowStartMilliseconds", 3200, "3.2 s"],
        ["powerMilliwatts", 640, "640 mW"],
        ["powerMilliwatts", 2400, "2.4 W"],
        ["Instructions", 931.327, "931.33"],
        ["Malloc(total)", 0, "0"],
        ["Instructions", 1_234_567, "1.23M"],
    ])("%s %p", (metric, value, expected) => {
        expect(formatValue(metric, value)).toBe(expected);
    });

    test("missing", () => {
        expect(formatValue("Instructions", null)).toBe("—");
    });
});

describe("formatValues", () => {
    test.each([
        ["player.physFootprintBytes", [276_561_919, 1_274_019_839, null], ["264 MiB", "1,215 MiB", "—"]],
        ["total.cpuPercentX100", [936, 1804], ["9.36%", "18%"]],
        ["total.instructionsPerFrame", [2_869_247, 13_541_375], ["2.87 M", "13.5 M"]],
        ["total.instructionsPerFrame", [0, 512], ["0", "512"]],
        ["total.powerMilliwatts", [7, 1500], ["7 mW", "1,500 mW"]],
    ])("%p %p", (metric, values, expected) => {
        expect(formatValues(metric, values)).toEqual(expected);
    });
});

describe("relativeChange", () => {
    test("percent", () => {
        expect(formatChange(relativeChange(200, 210))).toBe("+5%");
        expect(formatChange(relativeChange(200, 190))).toBe("-5%");
        expect(formatChange(relativeChange(0, 0))).toBe("0%");
    });

    test("undefined from zero or missing", () => {
        expect(relativeChange(0, 5)).toBeUndefined();
        expect(relativeChange(null, 5)).toBeUndefined();
        expect(formatChange(undefined)).toBe("—");
    });
});

describe("formatDelta", () => {
    test.each([
        ["executable.sliceBytes", 12 * 1024, "+12 KiB"],
        ["executable.sliceBytes", -1536, "-1.5 KiB"],
        ["executable.dylibCount", 1, "+1"],
        ["executable.dylibCount", 0, "0"],
    ])("%s %p", (metric, delta, expected) => {
        expect(formatDelta(metric, delta)).toBe(expected);
    });
});
