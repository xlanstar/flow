// Build-time only (vite.config.ts): trims the client bundle of each doc and tells prerender its chunk.
import path from "node:path";

import { parseAst, type Plugin } from "vite";

/** Server-only exports of a compiled doc: `.md` routes, `llms-full.txt` and the search index read them. */
const serverOnlyExports = new Set(["_markdown", "structuredData"]);
const docModule = /\.md\?(?:.*&)?collection=docs(?:&|$)/;
const virtualId = "virtual:doc-chunks";
const resolvedVirtualId = `\0${virtualId}`;

/**
 * - Client: drops `serverOnlyExports`, about half of each doc chunk.
 * - `virtual:doc-chunks`: doc path (`architecture/rendering.md`) → client chunk URL, for a modulepreload in the
 *   prerendered page. Empty in the client and in dev; TanStack Start builds the client before the server.
 */
export function docsBundle(docsDir: string): Plugin[] {
    let chunks: Record<string, string> = {};
    return [
        {
            name: "flow:docs-client-exports",
            enforce: "post",
            applyToEnvironment: (environment) => environment.config.consumer === "client",
            transform: {
                filter: { id: docModule },
                handler(code, id) {
                    const program = parseAst(code, { lang: "js" });
                    let out = code;
                    let removed = 0;
                    for (const node of program.body) {
                        if (node.type !== "ExportNamedDeclaration" || node.declaration?.type !== "VariableDeclaration")
                            continue;
                        const names = node.declaration.declarations.map((d) =>
                            d.id.type === "Identifier" ? d.id.name : "",
                        );
                        if (!names.every((name) => serverOnlyExports.has(name))) continue;
                        if (code.slice(node.start, node.declaration.start).trimEnd() !== "export")
                            throw new Error(`${id}: unexpected export syntax`);
                        // Same length, so the source map stays valid; the unused const is then tree-shaken.
                        out = out.slice(0, node.start) + "      " + out.slice(node.start + 6);
                        removed += names.length;
                    }
                    if (removed !== serverOnlyExports.size)
                        throw new Error(`${id}: expected exports ${[...serverOnlyExports].join(", ")}`);
                    return { code: out, map: null };
                },
            },
            generateBundle(_options, bundle) {
                for (const chunk of Object.values(bundle)) {
                    const id = chunk.type === "chunk" ? chunk.facadeModuleId : null;
                    if (!id || !docModule.test(id)) continue;
                    chunks[path.relative(docsDir, id.split("?")[0]!)] = `/${chunk.fileName}`;
                }
            },
        },
        {
            name: "flow:doc-chunks",
            buildStart() {
                if (this.environment.config.consumer === "client") chunks = {};
            },
            resolveId: (id) => (id === virtualId ? resolvedVirtualId : undefined),
            load(id) {
                if (id !== resolvedVirtualId) return;
                const value = this.environment.config.consumer === "server" ? chunks : {};
                return `export default ${JSON.stringify(value)};`;
            },
        },
    ];
}
