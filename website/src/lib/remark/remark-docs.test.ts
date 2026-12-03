import { describe, expect, test } from "bun:test";
import { mkdtempSync, mkdirSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";

import { remark } from "remark";
import remarkGfm from "remark-gfm";
import { VFile } from "vfile";

import { remarkDocs } from "./remark-docs";

const root = mkdtempSync(path.join(tmpdir(), "flow-docs-"));
const docsDir = path.join(root, "docs");
mkdirSync(docsDir);
writeFileSync(path.join(root, "AGENTS.md"), "# Agents\n");
writeFileSync(path.join(docsDir, "requirements.md"), "# Req\n\n## PERF 效能\n");
mkdirSync(path.join(root, "roadmap"));
writeFileSync(path.join(root, "roadmap", "plan.md"), "# Plan\n");
mkdirSync(path.join(root, "roadmap-old"));
writeFileSync(path.join(root, "roadmap-old", "x.md"), "# X\n");

function run(markdown: string) {
    const file = new VFile({ path: path.join(docsDir, "PAGE.md"), value: markdown, data: { frontmatter: {} } });
    const tree = remark()
        .use(remarkGfm)
        .use(remarkDocs, { docsDir, repoRoot: root, ref: "v1.2.3" })
        .runSync(remark().use(remarkGfm).parse(file), file);
    return { tree, frontmatter: file.data.frontmatter as { title?: string; description?: string } };
}

describe("remarkDocs", () => {
    test("title and description from the H1 and the blockquote after it", () => {
        const { tree, frontmatter } = run("# Flow 架構\n\n> 範圍：macOS\n> 定位：播放器\n\n## A\n");
        expect(frontmatter).toEqual({ title: "Flow 架構", description: "範圍：macOS\n定位：播放器" });
        expect(tree.children.map((node) => node.type)).toEqual(["heading"]);
    });

    test("links into docs/ and the repo", () => {
        const { tree } = run(
            "# T\n\n[a](requirements.md#perf-效能) [b](../AGENTS.md#principles) [c](https://example.com) [d](#t)\n",
        );
        const urls: string[] = [];
        JSON.stringify(tree, (key, value) => {
            if (key === "url") urls.push(value);
            return value;
        });
        expect(urls).toEqual([
            "/docs/requirements#perf-效能",
            "https://github.com/xlanstar/flow/blob/v1.2.3/AGENTS.md#principles",
            "https://example.com",
            "#t",
        ]);
    });

    test("a sibling named like roadmap/ is allowed", () => {
        expect(() => run("# T\n\n[x](../roadmap-old/x.md)\n")).not.toThrow();
    });

    test.each([
        ["missing file", "# T\n\n[x](NOPE.md)\n", /no file docs\/NOPE.md/],
        ["missing anchor", "# T\n\n[x](requirements.md#nope)\n", /no heading "#nope"/],
        ["missing own anchor", "# T\n\n[x](#nope)\n", /no heading for "#nope"/],
        ["missing repo file", "# T\n\n[x](../NOPE.md)\n", /no file NOPE.md/],
        ["malformed escape in a path", "# T\n\n[x](NOPE%.md)\n", /no file docs\/NOPE%.md/],
        ["malformed escape in an anchor", "# T\n\n[x](#100%)\n", /no heading for "#100%"/],
        ["link to roadmap/", "# T\n\n[x](../roadmap/plan.md)\n", /must not link to roadmap/],
        ["reference to roadmap/", "# T\n\n[x][r]\n\n[r]: ../roadmap/plan.md\n", /must not link to roadmap/],
        ["image in roadmap/", "# T\n\n![x](../roadmap/plan.md)\n", /must not link to roadmap/],
        ["roadmap/ in another case", "# T\n\n[x](../Roadmap/plan.md)\n", /must not link to roadmap/],
        ["root-relative roadmap/", "# T\n\n[x](/roadmap/plan.md)\n", /must not link to roadmap/],
        [
            "GitHub roadmap/",
            "# T\n\n[x](https://github.com/xlanstar/flow/blob/main/roadmap/plan.md)\n",
            /must not link to roadmap/,
        ],
        ["HTML link to roadmap/", '# T\n\n<a href="../roadmap/plan.md">x</a>\n', /must not link to roadmap/],
        ["no title", "text\n", /no title/],
    ])("fails on %s", (_name, markdown, error) => {
        expect(() => run(markdown)).toThrow(error);
    });
});
