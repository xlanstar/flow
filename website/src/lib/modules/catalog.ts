import * as v from "valibot";

// community/modules.json, the Community Modules list (docs/architecture/modules.md#community-modules). Same rules as
// `ModuleCatalog` of FlowModuleFormat, which Flow and `flow-module catalog lint` read; strict here, so a misspelt key
// fails the PR rather than being ignored.

/** Reverse DNS of ASCII letters, digits, and `-`, as `ModuleManifest.checkID`. */
const moduleId = /^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$/;
const firstPartyPrefix = "dev.lanstar.flow.";
/** semver.org's grammar. */
const semver =
    /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-((?:0|[1-9]\d*|\d*[A-Za-z-][\dA-Za-z-]*)(?:\.(?:0|[1-9]\d*|\d*[A-Za-z-][\dA-Za-z-]*))*))?(?:\+([\dA-Za-z-]+(?:\.[\dA-Za-z-]+)*))?$/;

function isHttps(text: string): boolean {
    try {
        const url = new URL(text);
        return url.protocol === "https:" && url.hostname !== "";
    } catch {
        return false;
    }
}

const nonEmpty = v.pipe(v.string(), v.minLength(1, "must not be empty"));
const https = v.pipe(v.string(), v.check(isHttps, "must be an https URL"));

export const catalogEntrySchema = v.strictObject({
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

export const catalogSchema = v.strictObject({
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
    let json: unknown;
    try {
        json = JSON.parse(text);
    } catch (error) {
        throw new Error(`${file}: ${(error as Error).message}`, { cause: error });
    }
    const result = v.safeParse(catalogSchema, json);
    if (!result.success) {
        const problems = result.issues.map((issue) => {
            const path = v.getDotPath(issue);
            return path ? `${path}: ${issue.message}` : issue.message;
        });
        throw new Error(`${file}:\n${problems.join("\n")}`);
    }
    return result.output;
}

/** By name, as the page lists them. */
export function sortedModules(catalog: Catalog): CatalogEntry[] {
    return catalog.modules.toSorted(
        (a, b) => a.name.localeCompare(b.name, "en", { sensitivity: "base" }) || a.id.localeCompare(b.id),
    );
}

/** `https://github.com/owner/repo` → `github.com/owner/repo`. */
export function displayUrl(url: string): string {
    return url.replace(/^https:\/\//, "").replace(/\/$/, "");
}

/** `/modules.md`: a table of the modules, then how to install them. */
export function catalogMarkdown(catalog: Catalog, pageUrl: string, docsUrl: string): string {
    const cell = (text: string) => text.replaceAll("|", "\\|").replaceAll("\n", " ");
    const lines = [
        "# Community Modules",
        "",
        `URL: ${pageUrl}`,
        "",
        `社群開發的 Flow 模組，以 PR 審查後列入；每個模組釘住版本與 SHA-256。在 Flow 的「設定 › 模組」安裝，或下載 \`.flowmodule\` 後以 Flow 開啟。提交方式見 ${docsUrl}。`,
        "",
    ];
    const modules = sortedModules(catalog);
    if (modules.length === 0) {
        lines.push("目前沒有模組。");
    } else {
        lines.push(
            "| 模組 | 說明 | 版本 | ABI | 授權 | 原始碼 | 下載 | SHA-256 |",
            "| --- | --- | --- | --- | --- | --- | --- | --- |",
        );
        for (const module of modules) {
            lines.push(
                `| ${cell(module.name)} (\`${module.id}\`) | ${cell(module.description)} | ${module.version} | ${module.abi} | ${cell(module.license)} | ${module.repository} | ${module.url} | \`${module.sha256}\` |`,
            );
        }
    }
    return `${lines.join("\n")}\n`;
}
