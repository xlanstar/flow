// Build-time only (vite.config.ts): trims the client bundle of each doc and tells prerender its chunk.
import path from "node:path";

import { parseSync, type Plugin } from "vite";

import { chunkUrls } from "./vite-chunks.ts";

/** Server-only exports of a compiled doc: `.md` routes, `llms-full.txt` and the search index read them. */
const serverOnlyExports = new Set(["_markdown", "structuredData"]);
const docModule = /\.md\?(?:.*&)?macro_id=/;

/**
 * - Client: drops `serverOnlyExports`, about half of each doc chunk.
 * - `virtual:doc-chunks`: doc path (`architecture/rendering.md`) → client chunk URL, for a modulepreload in the
 *   prerendered page.
 */
export function docsBundle(docsDir: string): Plugin[] {
    return [
        {
            name: "flow:docs-client-exports",
            enforce: "post",
            applyToEnvironment: (environment) => environment.config.consumer === "client",
            transform: {
                filter: { id: docModule },
                handler(code, id) {
                    const { program, errors } = parseSync(id, code, { lang: "js" });
                    if (errors.length > 0) throw new Error(`${id}: ${errors[0]!.message}`);
                    let out = code;
                    let removed = 0;
                    for (const node of program.body) {
                        if (node.type !== "ExportNamedDeclaration") continue;
                        const { declaration } = node;
                        let names: (string | undefined)[];
                        if (declaration?.type === "FunctionDeclaration") names = [declaration.id?.name];
                        else if (declaration?.type === "VariableDeclaration")
                            names = declaration.declarations.map((d) => (d.id.type === "Identifier" ? d.id.name : ""));
                        else continue;
                        if (!names.every((name) => name && serverOnlyExports.has(name))) continue;
                        if (code.slice(node.start, declaration.start).trimEnd() !== "export")
                            throw new Error(`${id}: unexpected export syntax`);
                        // Same length, so the source map stays valid; what is unused then is tree-shaken.
                        out = out.slice(0, node.start) + "      " + out.slice(node.start + 6);
                        removed += names.length;
                    }
                    if (removed !== serverOnlyExports.size)
                        throw new Error(`${id}: expected exports ${[...serverOnlyExports].join(", ")}`);
                    return { code: out, map: null };
                },
            },
        },
        chunkUrls("virtual:doc-chunks", (id) =>
            docModule.test(id) ? path.relative(docsDir, id.split("?")[0]!) : undefined,
        ),
    ];
}
