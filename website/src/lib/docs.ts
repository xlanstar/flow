// The compiled files of docs/, for the server and the browser; source.config.ts has the options of the compiler.
import { defineCollections, type MacroClientDoc } from "fumadocs-mdx/macro";
import * as v from "valibot";

export const docs = defineCollections({
    type: "doc",
    dir: "../docs",
    // `title` and `description` fall back to the H1 and the blockquote after it (remarkDocs).
    schema: v.object({
        title: v.optional(v.string()),
        description: v.optional(v.string()),
    }),
    postprocess: {
        // Without `headingIds: false`, headings end with `[#id]`.
        includeProcessedMarkdown: { headingIds: false },
    },
});

export interface DocInfo {
    title: string;
    description: string;
    /** The description with its line breaks. */
    lead: string;
}

/** Of a compiled doc: the entries of `docs` have the frontmatter as written, without what remarkDocs adds. */
export async function docInfo(doc: Pick<MacroClientDoc, "load">): Promise<DocInfo> {
    // oxlint-disable-next-line no-underscore-dangle -- the name is Fumadocs'
    const { title = "", description: lead = "" } = (await doc.load())._exports.frontmatter as Partial<DocInfo>;
    return { title, description: lead.replace(/\s*\n\s*/g, " "), lead };
}
