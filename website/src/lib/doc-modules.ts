// Docs for the `/docs/$` route; its loader runs here both in prerender and on client navigation.
import type { MacroClientDoc } from "fumadocs-mdx/macro";
import docChunks from "virtual:doc-chunks";

import { docs } from "./docs";

const client = docs.client();

/** The file of `slug` relative to `docs/`, or `undefined` when there is none. */
export function docPath(slug: string): string | undefined {
    return [`${slug}.md`, `${slug}/index.md`].find((path) => client.get(path));
}

/** The doc at a `docPath`, which loads its chunk once; `body` suspends while hydration still loads it. */
export function getDocModule(path: string): MacroClientDoc {
    return client.get(path)!;
}

/** The client chunk of `path`, set only in prerender. */
export function docChunk(path: string): string | undefined {
    return docChunks[path];
}
