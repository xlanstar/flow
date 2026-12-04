import { describe, expect, test } from "bun:test";

import { categoryOf, groupByCategory } from "./category";

describe("categoryOf", () => {
    test.each([
        ["startup.firstFrameMicroseconds", "startup"],
        ["seek.firstFrameMicrosecondsP50", "seek"],
        ["reselect.stallMicrosecondsP90", "reselect"],
        ["totalCPUPercentX100", "cpu"],
        ["cpuPercentX100", "cpu"],
        ["cyclesPerFrame", "cpu"],
        ["engineThreadsCPUMicroseconds", "cpu"],
        ["physFootprintPeakBytes", "memory"],
        ["nonGraphicsFootprintBytes", "memory"],
        ["metalAllocatedBytes", "memory"],
        ["engineThreadsMallocsPerFrame", "memory"],
        ["framesDropped", "frames"],
        ["fpsX100", "frames"],
        ["presentJitterMicrosecondsP95", "frames"],
        ["cadenceBreaks", "frames"],
        ["surfaceMismatches", "frames"],
        ["gpuTimeNanosecondsP50", "gpu"],
        ["powerMilliwatts", "power"],
        ["pkgIdleWakeupsPerSecondX100", "power"],
        ["executable.__TEXT.bytes", "executable"],
        ["totalBytes", "executable"],
        ["modules.FlowGraph.symbolBytes", "modules"],
        ["frameworks.libavcodec.framework.bytes", "bundled"],
        ["metallibs.Contents/Resources/x.metallib.bytes", "bundled"],
        ["resources.Assets.car.bytes", "bundled"],
        ["threads.Flow.Render.cpuPercentX100", "threads"],
        ["threads.Flow.Render.mallocs", "threads"],
        ["processes.VTDecoderXPCService.cpuPercentX100", "threads"],
        ["counters.gpuCopy", "counters"],
        ["Time(wallclock)", "builtin"],
        ["Malloc(total)", "builtin"],
        ["environment.screenLocked", "environment"],
        ["somethingNew", "other"],
    ])("%s → %s", (metric, id) => {
        expect(categoryOf(metric).id).toBe(id);
    });
});

test("groupByCategory keeps display order and drops empty groups", () => {
    const groups = groupByCategory(["somethingNew", "environment.screenLocked", "fpsX100"], (m) => m);
    expect(groups.map(([c, list]) => [c.id, list])).toEqual([
        ["frames", ["fpsX100"]],
        ["environment", ["environment.screenLocked"]],
        ["other", ["somethingNew"]],
    ]);
});
