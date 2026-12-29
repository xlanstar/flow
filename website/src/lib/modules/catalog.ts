// Build time only: reads community/ of the checkout; the page imports only types.
import { readFileSync } from "node:fs";
import path from "node:path";

import * as v from "valibot";

import { markdownTable } from "../markdown-table.ts";
import { parseJson } from "../parse-json.ts";
import { repoRoot } from "../project.ts";
import { siteUrl } from "../site.ts";
import { docsUrl, modulesUrl } from "../urls.ts";

// community/modules.json, the Community Modules list (docs/architecture/modules.md#community-modules). Same rules as
// `ModuleCatalog` of FlowModuleFormat, which Flow and `flow-module catalog lint` read; strict here, so a misspelt key
// fails the PR rather than being ignored.

/** Reverse DNS of ASCII letters, digits, and `-`, as `ModuleManifest.checkID`. */
const moduleId = /^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$/;
const firstPartyPrefix = "dev.lanstar.flow.";
/** semver.org's grammar. */
const semver =
    /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-((?:0|[1-9]\d*|\d*[A-Za-z-][\dA-Za-z-]*)(?:\.(?:0|[1-9]\d*|\d*[A-Za-z-][\dA-Za-z-]*))*))?(?:\+([\dA-Za-z-]+(?:\.[\dA-Za-z-]+)*))?$/;

const nonEmpty = v.pipe(v.string(), v.nonEmpty("must not be empty"));
/** `new URL` alone also takes `HTTPS:`, `https:host`, and `https:///host`, which Flow rejects. */
const https = v.pipe(
    v.string(),
    v.check((text) => /^https:\/\/[^/]/.test(text) && URL.canParse(text), "must be an https URL"),
);

const catalogEntrySchema = v.strictObject({
    id: v.pipe(
        v.string(),
        v.maxLength(255, "must be at most 255 characters"),
        v.regex(moduleId, "must be reverse DNS, e.g. com.example.hello"),
        v.check((id) => !id.toLowerCase().startsWith(firstPartyPrefix), `must not start with ${firstPartyPrefix}`),
    ),
    name: nonEmpty,
    description: nonEmpty,
    version: v.pipe(v.string(), v.regex(semver, "must be SemVer, e.g. 1.2.0")),
    abi: v.pipe(v.number(), v.integer(), v.minValue(0)),
    url: https,
    sha256: v.pipe(v.string(), v.regex(/^[0-9a-f]{64}$/, "must be 64 lowercase hex digits")),
    repository: https,
    license: nonEmpty,
});

const catalogSchema = v.strictObject({
    modules: v.pipe(
        v.array(catalogEntrySchema),
        v.check((modules) => {
            const ids = modules.map((module) => module.id.toLowerCase());
            return new Set(ids).size === ids.length;
        }, "lists an id twice"),
    ),
});

export type CatalogEntry = v.InferOutput<typeof catalogEntrySchema>;
export type Catalog = v.InferOutput<typeof catalogSchema>;

/** Parses and checks the list; throws naming `file` and each problem's path. */
export function parseCatalog(text: string, file: string): Catalog {
    return parseJson(text, file, catalogSchema);
}

/** community/modules.json, checked; the build fails if it does not check out. */
export function loadCatalog(): Catalog {
    const file = "community/modules.json";
    return parseCatalog(readFileSync(path.join(repoRoot, file), "utf8"), file);
}

/** By name, as the page lists them. */
export function sortedModules(catalog: Catalog): CatalogEntry[] {
    return catalog.modules.toSorted(
        (a, b) => a.name.localeCompare(b.name, "en", { sensitivity: "base" }) || a.id.localeCompare(b.id),
    );
}

/** `/modules.md`: how to install the modules, then a table of them. */
export function catalogMarkdown(catalog: Catalog): string {
    const header = ["Module", "Description", "Version", "ABI", "License", "Source", "Download", "SHA-256"];
    const rows = sortedModules(catalog).map((module) => [
        `${module.name} (\`${module.id}\`)`,
        module.description,
        module.version,
        String(module.abi),
        module.license,
        module.repository,
        module.url,
        `\`${module.sha256}\``,
    ]);
    const align = header.map(() => "left" as const);
    return `# Community Modules

URL: ${siteUrl}${modulesUrl}

Flow modules by the community, listed after a pull request review; each is pinned to a version and its SHA-256. Install them in Flow (Settings › Modules), or download the \`.flowmodule\` and open it with Flow. To submit one, see ${siteUrl}${docsUrl("module-sdk")}#community-modules.

${rows.length > 0 ? markdownTable(header, rows, align) : "No modules."}
`;
}
