// Paths that routes, prerendering (vite.config.ts) and the Worker must agree on; Links use the typed route paths.

export const benchmarkUrl = "/benchmark";
export const benchmarkMarkdownUrl = "/benchmark.md";
export const modulesUrl = "/modules";
export const modulesMarkdownUrl = "/modules.md";
/** The Community Modules list Flow reads (docs/architecture/modules.md#community-modules). */
export const catalogUrl = "/modules.json";
export const llmsUrl = "/llms.txt";
export const llmsFullUrl = "/llms-full.txt";
export const searchIndexUrl = "/api/search.json";
export const sitemapUrl = "/sitemap.xml";
export const robotsUrl = "/robots.txt";

const kebabCase = /^[a-z0-9]+(?:-[a-z0-9]+)*$/;

/** Slug segments of a docs file: `getting-started.md` → `getting-started`; throws unless every segment is kebab-case. */
export function slugSegments(segments: readonly string[]): string[] {
    const bad = segments.find((segment) => !kebabCase.test(segment));
    if (bad !== undefined) throw new Error(`docs/${segments.join("/")}.md: "${bad}" is not kebab-case`);
    return [...segments];
}

/** Slug of a docs page, `""` for the overview. */
export function docsUrl(slug: string): string {
    return slug ? `/docs/${slug}` : "/docs";
}

export function markdownUrl(slug: string): string {
    return `/docs/${slug || "index"}.md`;
}

/** The slug of a `.md` splat (`architecture.md`, `index.md`), or `undefined`. */
export function slugFromMarkdown(splat: string): string | undefined {
    if (!splat.endsWith(".md")) return undefined;
    const slug = splat.slice(0, -".md".length);
    return slug === "index" ? "" : slug;
}

/** Chart data of one target on one machine. */
export function seriesUrl(baseline: string, target: string): string {
    return `${benchmarkUrl}/${encodeURIComponent(baseline)}/${encodeURIComponent(target)}.json`;
}

/** The `.md` URL of an HTML page that has one. */
export function alternateMarkdown(pathname: string): string | undefined {
    const path = pathname.replace(/\/+$/, "") || "/";
    if (path === benchmarkUrl) return benchmarkMarkdownUrl;
    if (path === modulesUrl) return modulesMarkdownUrl;
    if (path === docsUrl("")) return markdownUrl("");
    const match = /^\/docs\/(.+)$/.exec(path);
    if (match?.[1] && !match[1].includes(".")) return markdownUrl(match[1]);
    return undefined;
}

/** Text files whose Content-Type the Worker sets (DESIGN.md §8). */
export function isTextFile(pathname: string): boolean {
    return pathname.endsWith(".md") || pathname === llmsUrl || pathname === llmsFullUrl;
}
