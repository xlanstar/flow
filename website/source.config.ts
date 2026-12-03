import path from "node:path";

import { remarkMdxMermaid } from "fumadocs-core/mdx-plugins/remark-mdx-mermaid";
import { defineConfig, defineDocs } from "fumadocs-mdx/config";
import * as v from "valibot";

import { readVersion, repoRoot } from "./src/lib/project.ts";
import { remarkChart } from "./src/lib/remark/remark-chart.ts";
import { remarkDocs } from "./src/lib/remark/remark-docs.ts";
import { gitRefFor } from "./src/lib/site.ts";

export const docs = defineDocs({
    dir: "../docs",
    docs: {
        // `title` and `description` fall back to the H1 and the blockquote after it (remarkDocs).
        schema: v.object({
            title: v.optional(v.string()),
            description: v.optional(v.string()),
        }),
        postprocess: {
            // Without `headingIds: false`, headings end with `[#id]`.
            includeProcessedMarkdown: { headingIds: false },
        },
    },
});

export default defineConfig({
    mdxOptions: {
        // github-dark comments are 3.75:1 on dark code blocks; -default keeps them above 4.5:1.
        rehypeCodeOptions: { themes: { light: "github-light", dark: "github-dark-default" } },
        remarkPlugins: (plugins) => [
            // Before remarkDocs, which removes the other HTML comments.
            remarkChart,
            [remarkDocs, { docsDir: path.join(repoRoot, "docs"), repoRoot, ref: gitRefFor(readVersion()) }],
            ...plugins,
            remarkMdxMermaid,
        ],
    },
});
