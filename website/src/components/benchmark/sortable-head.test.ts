import { describe, expect, test } from "bun:test";

import { compareBy, nextSort } from "./sortable-head";

describe("nextSort", () => {
    test("cycles first direction, the opposite, then none", () => {
        const first = nextSort<string>(null, "a", "descending");
        expect(first).toEqual({ key: "a", direction: "descending" });
        const second = nextSort(first, "a", "descending");
        expect(second).toEqual({ key: "a", direction: "ascending" });
        expect(nextSort(second, "a", "descending")).toBeNull();
    });

    test("another column restarts at its first direction", () => {
        expect(nextSort({ key: "a", direction: "ascending" }, "b", "ascending")).toEqual({
            key: "b",
            direction: "ascending",
        });
    });
});

describe("compareBy", () => {
    test("keeps missing values last in both directions", () => {
        const values = [2, undefined, 1, 3];
        expect(values.toSorted((a, b) => compareBy(a, b, "ascending"))).toEqual([1, 2, 3, undefined]);
        expect(values.toSorted((a, b) => compareBy(a, b, "descending"))).toEqual([3, 2, 1, undefined]);
    });
});
