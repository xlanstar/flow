import { describe, expect, test } from "bun:test";

import { catalogMarkdown, loadCatalog, parseCatalog, sortedModules } from "./catalog.ts";

const valid = {
    id: "com.example.av1",
    name: "AV1",
    description: "Decodes AV1.",
    version: "1.0.0",
    abi: 0,
    url: "https://github.com/example/av1/releases/download/1.0.0/com.example.av1-1.0.0.flowmodule",
    sha256: "ab".repeat(32),
    repository: "https://github.com/example/av1",
    license: "MIT",
};

function parse(modules: unknown[], extra: Record<string, unknown> = {}) {
    return parseCatalog(JSON.stringify({ modules, ...extra }), "modules.json");
}

test("community/modules.json checks out", () => {
    expect(loadCatalog).not.toThrow();
});

describe("parseCatalog", () => {
    test("reads a valid entry", () => {
        expect(parse([valid]).modules).toEqual([valid]);
        expect(parse([{ ...valid, version: "1.0.0-beta.2+exp.sha.5114f85" }]).modules).toHaveLength(1);
    });

    test.each([
        [{ id: "av1" }, "modules.0.id: must be reverse DNS"],
        [{ id: "Dev.Lanstar.Flow.av1" }, "modules.0.id: must not start with dev.lanstar.flow."],
        [{ name: "" }, "modules.0.name: must not be empty"],
        [{ version: "v1.0.0" }, "modules.0.version: must be SemVer"],
        [{ version: "01.0.0" }, "modules.0.version: must be SemVer"],
        [{ abi: 0.5 }, "modules.0.abi"],
        [{ sha256: "AB".repeat(32) }, "modules.0.sha256: must be 64 lowercase hex digits"],
        [{ url: "http://example.com/a.flowmodule" }, "modules.0.url: must be an https URL"],
        [{ url: "HTTPS://example.com/a.flowmodule" }, "modules.0.url: must be an https URL"],
        [{ url: "https:example.com/a.flowmodule" }, "modules.0.url: must be an https URL"],
        [{ url: "https:///a.flowmodule" }, "modules.0.url: must be an https URL"],
        [{ url: "https://exa mple.com/a.flowmodule" }, "modules.0.url: must be an https URL"],
        [{ repository: "github.com/example/av1" }, "modules.0.repository: must be an https URL"],
        [{ licence: "MIT" }, "modules.0.licence"],
    ])("rejects %o", (fields, message) => {
        expect(() => parse([{ ...valid, ...fields }])).toThrow(message);
    });

    test("rejects a missing key, an id listed twice, or another shape", () => {
        const { license: _, ...unlicensed } = valid;
        expect(() => parse([unlicensed])).toThrow("modules.0.license");
        expect(() => parse([valid, { ...valid, id: "COM.example.av1" }])).toThrow("lists an id twice");
        expect(() => parseCatalog("[]", "modules.json")).toThrow("modules.json");
        expect(() => parseCatalog("{", "modules.json")).toThrow("modules.json");
        expect(() => parse([], { generated: "today" })).toThrow("generated");
    });
});

describe("catalogMarkdown", () => {
    test("lists the modules by name", () => {
        const catalog = parse([valid, { ...valid, id: "com.example.ass", name: "ass | subs" }]);
        expect(sortedModules(catalog).map((module) => module.name)).toEqual(["ass | subs", "AV1"]);
        // Columns are padded.
        const markdown = catalogMarkdown(catalog).replaceAll(/ +/g, " ");
        expect(markdown).toContain("| ass \\| subs (`com.example.ass`) | Decodes AV1. | 1.0.0 | 0 | MIT |");
        expect(markdown.indexOf("com.example.ass")).toBeLessThan(markdown.indexOf("com.example.av1"));
        expect(markdown).toContain("https://flow.lanstar.dev/docs/module-sdk#community-modules");
    });

    test("says when there is none", () => {
        expect(catalogMarkdown(parse([]))).toContain("No modules.");
    });
});
