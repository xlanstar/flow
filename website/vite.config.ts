import path from "node:path";

import { lingui } from "@lingui/vite-plugin";
import tailwindcss from "@tailwindcss/vite";
import { devtools } from "@tanstack/devtools-vite";
import { tanstackStart } from "@tanstack/react-start/plugin/vite";
import { redact } from "@tanstack/redact/vite";
import react from "@vitejs/plugin-react";
import mdx from "fumadocs-mdx/vite";
import { defineConfig } from "vite";

import { historyTargets } from "./src/lib/benchmark/load.ts";
import { defaultLocale, locales, localizePath } from "./src/lib/locale.ts";
import { readVersion, repoRoot } from "./src/lib/project.ts";
import { docSlug, listDocs } from "./src/lib/remark/docs-index.ts";
import {
    benchmarkMarkdownUrl,
    catalogUrl,
    llmsFullUrl,
    llmsUrl,
    markdownUrl,
    modulesMarkdownUrl,
    robotsUrl,
    searchIndexUrl,
    seriesUrl,
    sitemapUrl,
} from "./src/lib/urls.ts";
import { chunkUrls } from "./src/lib/vite-chunks.ts";
import { docsBundle } from "./src/lib/vite-docs.ts";

const docSlugs = listDocs(path.join(repoRoot, "docs")).map(docSlug);

// Prerender finds pages through links only; nothing links to these.
const extraPages = [
    ...docSlugs.map((slug) => markdownUrl(slug)),
    markdownUrl(""),
    benchmarkMarkdownUrl,
    modulesMarkdownUrl,
    catalogUrl,
    ...[...historyTargets()].flatMap(([baseline, targets]) => targets.map((target) => seriesUrl(baseline, target))),
    llmsUrl,
    llmsFullUrl,
    searchIndexUrl,
    sitemapUrl,
    robotsUrl,
    // One 404.html per locale; Workers Static Assets serves the nearest. The rest of a locale is linked from its home.
    ...locales.map((locale) => localizePath("/404", locale)),
    ...locales.filter((locale) => locale !== defaultLocale).map((locale) => localizePath("/", locale)),
].map((page) => ({ path: page }));

export default defineConfig({
    define: {
        __FLOW_VERSION__: JSON.stringify(readVersion()),
    },
    resolve: {
        tsconfigPaths: true,
        alias: { "elkjs/lib/elk.bundled.js": path.resolve("src/lib/elk-stub.ts") },
    },
    server: {
        port: 3000,
        // docs/, Benchmarks/ and project.yml live outside website/.
        fs: { allow: [repoRoot] },
    },
    // Mermaid's chunks are large but load only on pages with a diagram.
    build: { chunkSizeWarningLimit: 1500 },
    // Redact also has to redirect the react imports of server dependencies.
    ssr: {
        noExternal: true,
        // The dev server runs inlined modules as ESM, where CommonJS fails; prebundling converts it.
        optimizeDeps: { include: ["@lingui/core > @lingui/message-utils > @messageformat/parser > moo"] },
    },
    plugins: [
        // Must come first; strips devtools from the build.
        devtools(),
        mdx(await import("./source.config.ts")),
        docsBundle(path.join(repoRoot, "docs")),
        // Before react(): the macros are part of the JSX.
        lingui({ macroTransform: true, failOnMissing: true, failOnCompileError: true }),
        chunkUrls("virtual:locale-chunks", (id) => /\/src\/locales\/([\w-]+)\.po$/.exec(id)?.[1]),
        tailwindcss(),
        tanstackStart({
            prerender: {
                enabled: true,
                crawlLinks: true,
                failOnError: true,
                // `<path>.html` and `404.html`; `<path>/index.html` makes Workers redirect to a trailing slash.
                autoSubfolderIndex: false,
                // The route file is benchmark/index.tsx, which is also discovered as `/benchmark/`.
                filter: (page) => page.path === "/" || !page.path.endsWith("/"),
            },
            pages: extraPages,
        }),
        react(),
        redact(),
    ],
});
