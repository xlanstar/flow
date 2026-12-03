export interface SidebarPage {
    slug: string;
    /** Shorter name for the sidebar; the page title otherwise. */
    title?: string;
    /** Pages nested under this one, listed after it in reading order. */
    pages?: readonly SidebarPage[];
}

export interface SidebarSection {
    title: string;
    pages: readonly SidebarPage[];
}

export type Sidebar = readonly SidebarSection[];

/** The only source of the docs order; every file of docs/ appears once. */
export const sidebar: Sidebar = [
    {
        title: "使用",
        pages: [
            { slug: "getting-started" },
            { slug: "installation" },
            { slug: "codecs" },
            { slug: "settings" },
            { slug: "cli" },
            { slug: "mcp" },
        ],
    },
    { title: "效能", pages: [{ slug: "compete" }] },
    { title: "開發", pages: [{ slug: "module-sdk", title: "模組開發" }] },
    {
        title: "專案",
        pages: [{ slug: "requirements", title: "需求清單" }],
    },
    // Always last, apart from the sections above.
    {
        title: "Reference",
        pages: [
            {
                slug: "architecture",
                title: "架構",
                pages: [
                    { slug: "architecture/packages" },
                    { slug: "architecture/engine" },
                    { slug: "architecture/rendering" },
                    { slug: "architecture/modules" },
                    { slug: "architecture/player-api" },
                    { slug: "architecture/audio" },
                    { slug: "architecture/subtitles" },
                ],
            },
            { slug: "properties", title: "Properties" },
            { slug: "benchmark", title: "Benchmark" },
            { slug: "brand", title: "品牌" },
        ],
    },
];

export const referenceSection = "Reference";

/** `pages` and their nested pages in reading order: each page before its children. */
export function flattenPages<T extends { pages?: readonly T[] }>(pages: readonly T[]): T[] {
    return pages.flatMap((page) => [page, ...flattenPages(page.pages ?? [])]);
}

/** Sidebar slugs in reading order. */
export const sidebarSlugs: string[] = sidebar.flatMap((section) =>
    flattenPages(section.pages).map((page) => page.slug),
);

/** Throws unless the sidebar and the docs match one to one. */
export function checkSidebar(slugs: readonly string[]): void {
    const errors: string[] = [];
    const files = new Set(slugs);
    const seen = new Set<string>();
    for (const slug of sidebarSlugs) {
        if (seen.has(slug)) errors.push(`"${slug}" appears more than once`);
        seen.add(slug);
        if (!files.has(slug)) errors.push(`"${slug}" has no file in docs/`);
    }
    for (const slug of slugs) {
        if (!seen.has(slug)) errors.push(`docs/ has "${slug}", add it to a section`);
    }
    if (sidebar.at(-1)?.title !== referenceSection) errors.push(`"${referenceSection}" must be the last section`);
    if (errors.length > 0) throw new Error(`src/lib/sidebar.ts:\n${errors.map((e) => `- ${e}`).join("\n")}`);
}
