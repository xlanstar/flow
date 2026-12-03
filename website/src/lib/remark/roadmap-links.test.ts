import { describe, expect, test } from "bun:test";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import path from "node:path";

import type { Definition, Image, Link } from "mdast";
import { remark } from "remark";
import remarkGfm from "remark-gfm";
import { visit } from "unist-util-visit";

import { indexAnchors, listDocs } from "./docs-index";
import { headingIds } from "./headings";

// The site build checks links inside docs/; roadmap/ and code comments are not built, so their references are checked here.
const repoRoot = path.resolve(import.meta.dir, "../../../..");
const docsDir = path.join(repoRoot, "docs");
const roadmapDir = path.join(repoRoot, "roadmap");
const parser = remark().use(remarkGfm);
const docsAnchors = indexAnchors(docsDir);

/** Heading anchors of any Markdown file in the repo, `undefined` if it does not exist. */
function anchorsOf(absolute: string): Set<string> | undefined {
    const inDocs = path.relative(docsDir, absolute);
    if (!inDocs.startsWith("..")) return docsAnchors.get(inDocs);
    if (!existsSync(absolute)) return undefined;
    return new Set(headingIds(parser.parse(readFileSync(absolute, "utf8"))).values());
}

/** Problems with `url` in `from`; links resolve case-sensitively, as on CI. */
function check(url: string, from: string): string[] {
    if (/^[a-z][a-z\d+.-]*:|^\/\//i.test(url)) return [];
    const at = url.indexOf("#");
    const target = at === -1 ? url : url.slice(0, at);
    let hash: string | undefined;
    let decoded: string;
    try {
        hash = at === -1 ? undefined : decodeURIComponent(url.slice(at + 1));
        decoded = decodeURI(target);
    } catch {
        return [`${url}: bad encoding`];
    }
    const absolute = target ? path.resolve(path.dirname(from), decoded) : from;
    const relative = path.relative(repoRoot, absolute);
    if (relative.startsWith("..")) return [`${url}: outside the repo`];
    if (!caseExact(relative)) return [`${url}: no file`];
    if (!absolute.endsWith(".md")) return [];
    const headings = anchorsOf(absolute);
    if (!headings) return [`${url}: no file`];
    return hash && !headings.has(hash) ? [`${url}: no heading`] : [];
}

/** Whether every segment of `relative` exists with this exact case. */
function caseExact(relative: string): boolean {
    let dir = repoRoot;
    for (const segment of relative.split(path.sep)) {
        if (!existsSync(dir) || !readdirSync(dir).includes(segment)) return false;
        dir = path.join(dir, segment);
    }
    return true;
}

describe("roadmap/", () => {
    test.each(listDocs(roadmapDir))("%s links resolve", (file) => {
        const from = path.join(roadmapDir, file);
        const urls: string[] = [];
        visit(parser.parse(readFileSync(from, "utf8")), ["link", "definition", "image"], (node) => {
            urls.push((node as Link | Definition | Image).url);
        });
        expect(urls.flatMap((url) => check(url, from))).toEqual([]);
    });
});

describe("code comments", () => {
    test("docs/ references resolve", () => {
        const tracked = Bun.spawnSync(["git", "ls-files", "-z"], { cwd: repoRoot }).stdout.toString().split("\0");
        const files = tracked.filter(
            (file) =>
                /\.(swift|metal|h|sh|py|ts|tsx|ya?ml|toml|md)$|(^|\/)zero-copy-allowlist$/.test(file) &&
                !/^(docs|roadmap)\/|^\.agents\/skills\/ui-ux-pro-max\//.test(file) &&
                existsSync(path.join(repoRoot, file)),
        );
        const broken = files.flatMap((file) => {
            const text = readFileSync(path.join(repoRoot, file), "utf8");
            const refs = text.matchAll(/(?<![\w/.])docs\/[\w/-]+\.md(?:#[^\s)）\]`"',;:：，。、.]+)?/g);
            return [...refs].flatMap(([ref]) =>
                check(ref, path.join(repoRoot, "x")).map((problem) => `${file}: ${problem}`),
            );
        });
        expect(broken).toEqual([]);
    });
});
