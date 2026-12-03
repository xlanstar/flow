// Build time only: runs inside fumadocs-mdx.
import { existsSync } from "node:fs";
import path from "node:path";

import { replaceSource } from "fumadocs-core/mdx-plugins/stringifier";
import type { Blockquote, Definition, Heading, Image, Link, Root } from "mdast";
import { toString } from "mdast-util-to-string";
import type { Transformer } from "unified";
import { visit } from "unist-util-visit";
import type { VFile } from "vfile";

import { githubBlob, repo } from "../site.ts";
import { docsUrl } from "../urls.ts";
import { docSlug, indexAnchors } from "./docs-index.ts";
import { headingIds } from "./headings.ts";

export interface RemarkDocsOptions {
    /** Absolute path of docs/. */
    docsDir: string;
    /** Absolute path of the repo root. */
    repoRoot: string;
    /** Git ref for links to files outside docs/. */
    ref: string;
}

interface Frontmatter {
    title?: string;
    description?: string;
}

/**
 * Heading ids, title and description from the H1 and the blockquote after it, links rewritten for the site, and
 * HTML comments removed.
 * The H1 is removed from both HTML and Markdown, the blockquote only from HTML, where it shows as the description.
 */
export function remarkDocs(options: RemarkDocsOptions): Transformer<Root, Root> {
    return (tree, file) => {
        const frontmatter = (file.data.frontmatter ??= {}) as Frontmatter;
        const ids = headingIds(tree);
        for (const [heading, id] of ids) {
            heading.data ??= {};
            heading.data.hProperties = { ...heading.data.hProperties, id };
        }

        // Comments are for authors and tools, such as the markers of a generated section.
        visit(tree, "html", (node, index, parent) => {
            if (!/^<!--[\s\S]*-->$/.test(node.value.trim())) {
                for (const [, url = ""] of node.value.matchAll(/\b(?:href|src)\s*=\s*["']([^"']*)["']/gi)) {
                    if (linksToRoadmap(url, file, options.repoRoot)) file.fail(`"${url}": ${noRoadmap}`);
                }
                return;
            }
            if (!parent || index === undefined) return;
            replaceSource(file, node, "");
            parent.children.splice(index, 1);
            return index;
        });

        // Links first: those in the blockquote leave the tree below but stay in the Markdown.
        const anchors = indexAnchors(options.docsDir);
        const ownAnchors = new Set(ids.values());
        visit(tree, ["link", "definition", "image"], (node) => {
            const target = node as Link | Definition | Image;
            const url = resolveUrl(target.url, file, options, anchors, ownAnchors);
            if (url === undefined || url === target.url) return;
            target.url = url;
            if (target.type === "link") replaceSource(file, target, (s) => `[${s.inner(target)}](${url})`);
            else if (target.type === "definition")
                replaceSource(file, target, `[${target.label ?? target.identifier}]: ${url}`);
            else replaceSource(file, target, `![${target.alt ?? ""}](${url})`);
        });

        const index = tree.children.findIndex((node) => node.type === "heading" && node.depth === 1);
        const h1 = frontmatter.title === undefined ? (tree.children[index] as Heading | undefined) : undefined;
        if (h1) {
            frontmatter.title = toString(h1);
            const next = tree.children[index + 1];
            let remove = 1;
            if (frontmatter.description === undefined && next?.type === "blockquote") {
                frontmatter.description = plainText(next);
                remove = 2;
            }
            replaceSource(file, h1, "");
            tree.children.splice(index, remove);
        }
        if (!frontmatter.title) file.fail("no title: add an H1 or a `title` in frontmatter");
    };
}

/** Plain text, one line per source line. */
function plainText(node: Blockquote): string {
    return toString(node, { includeImageAlt: false })
        .split("\n")
        .map((line) => line.replace(/\s+/g, " ").trim())
        .filter(Boolean)
        .join("\n");
}

function resolveUrl(
    url: string,
    file: VFile,
    { docsDir, repoRoot, ref }: RemarkDocsOptions,
    anchors: Map<string, Set<string>>,
    ownAnchors: Set<string>,
): string | undefined {
    if (linksToRoadmap(url, file, repoRoot)) file.fail(`"${url}": ${noRoadmap}`);
    if (/^[a-z][a-z\d+.-]*:|^\/\//i.test(url) || url.startsWith("/")) return undefined;
    const [pathPart = "", hash] = splitHash(url);
    if (!pathPart) {
        if (hash && !ownAnchors.has(hash)) file.fail(`no heading for "#${hash}"`);
        return undefined;
    }

    const absolute = path.resolve(path.dirname(file.path), safeDecode(decodeURI, pathPart));
    const inDocs = path.relative(docsDir, absolute);
    if (!inDocs.startsWith("..") && inDocs.endsWith(".md")) {
        const headings = anchors.get(inDocs);
        if (!headings) file.fail(`no file docs/${inDocs} for "${url}"`);
        if (hash && !headings.has(hash)) file.fail(`no heading "#${hash}" in docs/${inDocs}`);
        return `${docsUrl(docSlug(inDocs))}${hash ? `#${hash}` : ""}`;
    }

    const inRepo = path.relative(repoRoot, absolute);
    if (inRepo.startsWith("..")) file.fail(`"${url}" is outside the repo`);
    if (!existsSync(absolute)) file.fail(`no file ${inRepo} for "${url}"`);
    const repoPath = inRepo.split(path.sep).join("/");
    if (/\.(png|jpe?g|gif|svg|webp)$/i.test(repoPath)) {
        return `https://raw.githubusercontent.com/${repo}/${ref}/${repoPath}`;
    }
    return `${githubBlob(repoPath, ref)}${hash ? `#${hash}` : ""}`;
}

const noRoadmap = "docs/ must not link to roadmap/";
const githubRoadmap = new RegExp(
    `^https?://(?:github\\.com/${repo}/(?:blob|tree|raw)|raw\\.githubusercontent\\.com/${repo})/[^/]+/roadmap(?:[/?#]|$)`,
    "i",
);

/** docs/ describes what exists; only roadmap/ may point the other way (AGENTS.md). Case-insensitive, like macOS. */
function linksToRoadmap(url: string, file: VFile, repoRoot: string): boolean {
    if (githubRoadmap.test(url)) return true;
    if (/^[a-z][a-z\d+.-]*:|^\/\//i.test(url)) return false;
    if (/^\/roadmap(?:[/?#]|$)/i.test(url)) return true;
    const pathPart = url.split("#")[0] ?? "";
    if (!pathPart) return false;
    const decoded = safeDecode(decodeURI, pathPart);
    const inRepo = path.relative(repoRoot, path.resolve(path.dirname(file.path), decoded)).toLowerCase();
    return inRepo === "roadmap" || inRepo.startsWith(`roadmap${path.sep}`);
}

function splitHash(url: string): [string, string | undefined] {
    const at = url.indexOf("#");
    if (at === -1) return [url, undefined];
    return [url.slice(0, at), safeDecode(decodeURIComponent, url.slice(at + 1))];
}

/** `value` as is when it has a malformed escape (`100%`), so the link check names the file instead of throwing a bare `URIError`. */
function safeDecode(decode: (value: string) => string, value: string): string {
    try {
        return decode(value);
    } catch {
        return value;
    }
}
