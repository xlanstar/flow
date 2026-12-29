import { describe, expect, test } from "bun:test";

import type { Series, SeriesRun } from "./series";
import { composition, type Segment, moduleGroup, sizeEvents, sizeName } from "./size";

/** The English text of a segment's label. */
const text = (label: Segment["label"]) => (typeof label === "string" ? label : label.message);

test.each([
    ["executable.__TEXT.bytes", "__TEXT"],
    ["executable.dylibCount", "dylibCount"],
    ["executable.extraDylibCount", "extraDylibCount"],
    ["frameworks.libavcodec.framework.bytes", "libavcodec.framework"],
    ["metallibs.Contents/Resources/A.bundle/Contents/Resources/FlowMetal.metallib.bytes", "FlowMetal.metallib"],
    ["modules.FlowEngine.symbolBytes", "FlowEngine"],
    ["modules.<linker>.symbolBytes", "<linker>"],
    ["resources.Assets.car.bytes", "Assets.car"],
    ["resources.Metal_FlowMetal.bundle.bytes", "Metal_FlowMetal.bundle"],
    ["linkMap.symbolBytes", "linkMap.symbolBytes"],
    ["totalBytes", "totalBytes"],
])("sizeName %s", (metric, expected) => {
    expect(sizeName(metric)).toBe(expected);
});

test.each([
    ["modules.FlowEngine.symbolBytes", "flow"],
    ["modules.libavcodec.symbolBytes", "c"],
    ["modules.libswresample.symbolBytes", "c"],
    ["modules.libdav1d.symbolBytes", "c"],
    ["modules.libswiftCore.symbolBytes", "system"],
    ["modules.AppKit.symbolBytes", "system"],
])("moduleGroup %s", (metric, expected) => {
    expect(moduleGroup(metric)).toBe(expected as ReturnType<typeof moduleGroup>);
});

describe("composition", () => {
    test("executable, bundled files by size, and the rest", () => {
        const latest = new Map([
            ["totalBytes", 1000],
            ["executable.sliceBytes", 400],
            ["executable.__TEXT.bytes", 300],
            ["frameworks.a.framework.bytes", 100],
            ["frameworks.b.framework.bytes", 200],
            ["metallibs.x.metallib.bytes", 50],
            ["resources.Assets.car.bytes", 150],
        ]);
        expect(composition(latest)?.segments.map((s) => [text(s.label), s.value])).toEqual([
            ["Main executable", 400],
            ["b.framework", 200],
            ["Assets.car", 150],
            ["a.framework", 100],
            ["x.metallib", 50],
            ["Other files", 100],
        ]);
    });

    test("items under 1% go into the rest", () => {
        const latest = new Map([
            ["totalBytes", 1000],
            ["executable.sliceBytes", 900],
            ["frameworks.a.framework.bytes", 10],
            ["frameworks.b.framework.bytes", 9],
            ["resources.Assets.car.bytes", 5],
        ]);
        expect(composition(latest)?.segments.map((s) => [text(s.label), s.value])).toEqual([
            ["Main executable", 900],
            ["a.framework", 10],
            ["Other files", 90],
        ]);
        expect(
            composition(latest)
                ?.segments.at(-1)
                ?.parts?.map((s) => [text(s.label), s.value]),
        ).toEqual([
            ["b.framework", 9],
            ["Assets.car", 5],
            ["Not itemized", 76],
        ]);
    });

    test("without a total", () => {
        expect(composition(new Map([["executable.sliceBytes", 1]]))).toBeUndefined();
    });
});

describe("sizeEvents", () => {
    const run = (commit: string): SeriesRun => ({
        commit,
        dirty: false,
        date: "2026-01-01T00:00:00Z",
        macOS: "",
        xcode: "",
        swift: "",
        model: "",
    });
    const series = (metric: string, p50: (number | null)[]): Series => ({
        test: "Flow",
        metric,
        p25: p50,
        p50,
        p75: p50,
        p90: p50,
        p99: p50,
        samples: p50,
    });
    const all = [
        series("totalBytes", [100, 100, 130, 125]),
        series("executable.sliceBytes", [50, 50, 80, 75]),
        series("modules.A.symbolBytes", [10, 10, 30, 25]),
        series("modules.B.symbolBytes", [5, 5, 15, 15]),
    ];
    const runs = ["a", "b", "c", "d"].map(run);

    test("latest first, attributed changes by size", () => {
        expect(sizeEvents(all, runs, [0, 1, 2, 3], 5)).toEqual([
            { run: runs[3]!, total: -5, changes: [{ metric: "modules.A.symbolBytes", delta: -5 }] },
            {
                run: runs[2]!,
                total: 30,
                changes: [
                    { metric: "modules.A.symbolBytes", delta: 20 },
                    { metric: "modules.B.symbolBytes", delta: 10 },
                ],
            },
        ]);
    });

    test("limit and hidden runs", () => {
        expect(sizeEvents(all, runs, [0, 1, 2, 3], 1)).toHaveLength(1);
        expect(sizeEvents(all, runs, [0, 1], 5)).toEqual([]);
        expect(sizeEvents(all, runs, [0, 3], 5)[0]?.total).toBe(25);
    });

    test("dylib counts, none from a run before the metric", () => {
        const counts = [
            series("executable.dylibCount", [55, 56, 56]),
            series("executable.extraDylibCount", [null, 7, 8]),
        ];
        expect(sizeEvents(counts, runs, [0, 1, 2], 5)).toEqual([
            { run: runs[2]!, total: 0, changes: [{ metric: "executable.extraDylibCount", delta: 1 }] },
            { run: runs[1]!, total: 0, changes: [{ metric: "executable.dylibCount", delta: 1 }] },
        ]);
    });
});
