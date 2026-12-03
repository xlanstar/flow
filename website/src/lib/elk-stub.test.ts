import { expect, test } from "bun:test";
import { readdirSync, readFileSync } from "node:fs";
import path from "node:path";

// Diagrams use dagre, so if Mermaid imported elkjs by another path the e2e tests would pass with elkjs bundled.
test("Mermaid imports elkjs only by the path vite.config.ts aliases to the stub", () => {
    const dist = path.join(path.dirname(Bun.resolveSync("mermaid", import.meta.dir)), "chunks/mermaid.core");
    const specifiers = new Set<string>();
    for (const file of readdirSync(dist).filter((name) => name.endsWith(".mjs"))) {
        for (const match of readFileSync(path.join(dist, file), "utf8").matchAll(/from\s*["'](elkjs[^"']*)["']/g)) {
            specifiers.add(match[1] ?? "");
        }
    }
    expect([...specifiers]).toEqual(["elkjs/lib/elk.bundled.js"]);
});
