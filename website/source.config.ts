import path from "node:path";

import { createShikiHighlighter } from "fumadocs-core/highlight/shiki";
import { rehypeCodeFromHighlighter } from "fumadocs-core/mdx-plugins/rehype-code.core";
import { remarkMdxMermaid } from "fumadocs-core/mdx-plugins/remark-mdx-mermaid";
import { defineConfig } from "fumadocs-mdx/config";
import { createHighlighter, type ShikiTransformer } from "shiki";

import { readVersion, repoRoot } from "./src/lib/project.ts";
import { remarkChart } from "./src/lib/remark/remark-chart.ts";
import { remarkDocs } from "./src/lib/remark/remark-docs.ts";
import { gitRefFor } from "./src/lib/site.ts";

const highlighter = createShikiHighlighter(() => createHighlighter({ themes: [], langs: [] }), {
    // github-dark comments are 3.75:1 on dark code blocks; -default keeps them above 4.5:1.
    themes: { light: "github-light", dark: "github-dark-default" },
    defaultColor: false,
});

export default defineConfig({
    mdxOptions: {
        // Shiki in place of the default highlighter, which colors shell commands and Swift types differently.
        rehypeCodeOptions: false,
        rehypePlugins: [
            [
                rehypeCodeFromHighlighter,
                ({ transformers }: { transformers: ShikiTransformer[] }) => highlighter.override({ transformers }),
                { tokens: "html" },
            ],
        ],
        remarkPlugins: (plugins) => [
            // Before remarkDocs, which removes the other HTML comments.
            remarkChart,
            [remarkDocs, { docsDir: path.join(repoRoot, "docs"), repoRoot, ref: gitRefFor(readVersion()) }],
            ...plugins,
            remarkMdxMermaid,
        ],
    },
});
