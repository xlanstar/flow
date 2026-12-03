// Build time only.
import { readdirSync, readFileSync } from "node:fs";
import path from "node:path";

import { remark } from "remark";
import remarkGfm from "remark-gfm";

import { fileMemo } from "../file-memo.ts";
import { slugSegments } from "../urls.ts";
import { headingIds } from "./headings.ts";

const parser = remark().use(remarkGfm);

/** `getting-started.md` → `getting-started`; subdirectories keep their path. */
export function docSlug(file: string): string {
    return slugSegments(file.replace(/\.md$/, "").split(path.sep)).join("/");
}

/** Markdown files of `dir`, relative to it. */
export function listDocs(dir: string): string[] {
    return readdirSync(dir, { recursive: true, encoding: "utf8" })
        .filter((file) => file.endsWith(".md"))
        .sort();
}

const anchorsMemo = fileMemo<Map<string, Set<string>>>();

/** Heading anchors of each doc, keyed by path relative to `dir`. Parsed once per change, not once per doc. */
export function indexAnchors(dir: string): Map<string, Set<string>> {
    const files = listDocs(dir);
    return anchorsMemo(dir, files, () => {
        const out = new Map<string, Set<string>>();
        for (const file of files) {
            const tree = parser.parse(readFileSync(path.join(dir, file), "utf8"));
            out.set(file, new Set(headingIds(tree).values()));
        }
        return out;
    });
}
