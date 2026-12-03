import { describe, expect, test } from "bun:test";

import { formatRatio, parseCell, parseTable, seriesOrder } from "./data";
import { chartData, parseChartComment } from "./spec";

describe("parseCell", () => {
    test.each([
        ["1,215 MiB", { value: 1215, unit: "MiB", text: "1,215 MiB" }],
        ["23.9%", { value: 23.9, unit: "%", text: "23.9%" }],
        [" -2 ", { value: -2, unit: "", text: "-2" }],
        ["—", null],
        ["", null],
        ["n/a", undefined],
    ])("%p", (text, cell) => {
        expect(parseCell(text)).toEqual(cell);
    });
});

test("parseTable", () => {
    const table = parseTable([
        ["指標", "Flow", "mpv"],
        ["CPU", "9%", "—"],
    ]);
    expect(table).toEqual({
        columns: ["指標", "Flow", "mpv"],
        rows: [{ label: "CPU", cells: [{ value: 9, unit: "%", text: "9%" }, null] }],
    });
    expect(() => parseTable([["指標", "Flow"]])).toThrow(/at least one series and one row/);
    expect(() =>
        parseTable([
            ["指標", "Flow"],
            ["CPU", "fast"],
        ]),
    ).toThrow(`"CPU" × "Flow": "fast" is not a number`);
});

test("seriesOrder", () => {
    const cell = (value: number) => ({ value, unit: "", text: String(value) });
    const row = { label: "CPU", cells: [cell(3), null, cell(1), cell(3)] };
    expect(seriesOrder(row)).toEqual([0, 1, 2, 3]);
    expect(seriesOrder(row, "asc")).toEqual([2, 0, 3, 1]);
    expect(seriesOrder(row, "desc")).toEqual([0, 3, 2, 1]);
});

test("formatRatio", () => {
    expect(formatRatio(360, 200)).toBe("1.8×");
    expect(formatRatio(100, 200)).toBe("0.5×");
    expect(formatRatio(100, 0)).toBeUndefined();
    expect(formatRatio(undefined, 200)).toBeUndefined();
});

describe("parseChartComment", () => {
    test.each([
        ["<!-- chart bar scale=row ref=Flow -->", { type: "bar", options: { scale: "row", ref: "Flow" } }],
        ['<!--chart bar ref="Apple TV" stack-->', { type: "bar", options: { ref: "Apple TV", stack: "true" } }],
        ["<!-- chart -->", { type: undefined, options: {} }],
        ["<!-- compete:start -->", undefined],
        ["<!-- charts -->", undefined],
        ["<div>", undefined],
    ])("%p", (html, parsed) => {
        expect(parseChartComment(html)).toEqual(parsed);
    });
});

describe("chartData", () => {
    const rows = [
        ["指標", "Flow", "mpv"],
        ["CPU", "9%", "18%"],
        ["記憶體", "264 MiB", "805 MiB"],
    ];
    const comment = (text: string) => parseChartComment(`<!-- chart ${text} -->`)!;

    test("defaults", () => {
        expect(chartData(comment("bar scale=row"), rows).spec).toEqual({ type: "bar", scale: "row" });
        expect(chartData(comment("bar scale=row sort=asc"), rows).spec).toEqual({
            type: "bar",
            scale: "row",
            sort: "asc",
        });
        expect(chartData(comment("bar"), [rows[0]!, rows[1]!]).spec).toEqual({ type: "bar", scale: "shared" });
    });

    test.each([
        ["pie", /"pie" is not one of bar/],
        ["", /"" is not one of bar/],
        ["bar scale=log", /chart bar: scale: Invalid/],
        ["bar sort=up", /chart bar: sort: Invalid/],
        ["bar color=red", /chart bar: color: Invalid key/],
        ["bar scale=row ref=IINA", /ref "IINA" is not a column/],
        ["bar", /the table mixes units "%", "MiB"/],
    ])("fails on %p", (text, error) => {
        expect(() => chartData(comment(text), rows)).toThrow(error);
    });

    test("units must match within a row", () => {
        expect(() =>
            chartData(comment("bar scale=row"), [
                ["指標", "Flow", "mpv"],
                ["記憶體", "264 MiB", "1.2 GiB"],
            ]),
        ).toThrow(/row "記憶體" mixes units "MiB", "GiB"/);
    });
});
