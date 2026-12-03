import { expect, test } from "bun:test";

import { parseCompeteHistory, parseHistory } from "./schema";

const run = (date: string, extra = {}) =>
    JSON.stringify({
        baseline: "m4-max",
        commit: "abc",
        dirty: false,
        date,
        chip: "Apple M4 Max",
        model: "Mac16,6",
        macOS: "27.2",
        xcode: "Xcode 27.0",
        swift: "Swift 6.4",
        results: [],
        ...extra,
    });

test("sorted by date, unknown fields kept", () => {
    const runs = parseHistory(
        `${run("2026-11-02T00:00:00Z", { gpu: "40-core" })}\n\n${run("2026-11-01T00:00:00Z")}\n`,
        "h.jsonl",
    );
    expect(runs.map((r) => r.date)).toEqual(["2026-11-01T00:00:00Z", "2026-11-02T00:00:00Z"]);
    expect(runs[1]).toHaveProperty("gpu", "40-core");
});

test("errors name the file and line", () => {
    expect(() => parseHistory(`${run("2026-11-01T00:00:00Z")}\n{"baseline":1}`, "h.jsonl")).toThrow(/^h\.jsonl:2: /);
    expect(() => parseHistory("{", "h.jsonl")).toThrow(/^h\.jsonl:1: /);
});

test("compete records need players and display", () => {
    const line = (extra = {}) => run("2026-11-01T00:00:00Z", { baseline: "m4-max", ...extra });
    const runs = parseCompeteHistory(line({ players: { flow: "1.0.0" }, display: "Color LCD" }), "c.jsonl");
    expect(runs[0]?.players).toEqual({ flow: "1.0.0" });
    expect(() => parseCompeteHistory(line(), "c.jsonl")).toThrow(/^c\.jsonl:1: players: /);
});
