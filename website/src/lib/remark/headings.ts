import GithubSlugger from "github-slugger";
import type { Heading, Root } from "mdast";
import { toString } from "mdast-util-to-string";
import { visit } from "unist-util-visit";

/** Heading ids as GitHub renders them, the H1 included, so existing anchors keep working. */
export function headingIds(tree: Root): Map<Heading, string> {
    const slugger = new GithubSlugger();
    const ids = new Map<Heading, string>();
    visit(tree, "heading", (node) => {
        ids.set(node, slugger.slug(toString(node)));
    });
    return ids;
}
