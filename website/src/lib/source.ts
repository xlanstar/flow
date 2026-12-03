// Server only: imports every compiled doc.
import { docs } from "collections/server";
import type * as PageTree from "fumadocs-core/page-tree";
import { type InferPageType, llms, loader } from "fumadocs-core/source";

import type { NavPage, NavSection } from "./nav";
import { checkSidebar, flattenPages, sidebar, type SidebarPage } from "./sidebar";
import { siteName, siteUrl } from "./site";
import { docsUrl, markdownUrl, slugSegments } from "./urls";

export const source = loader({
    source: docs.toFumadocsSource(),
    baseUrl: "/docs",
    slugs: (_file, next) => slugSegments(next()),
    pageTree: {
        transformers: [
            {
                // Search indexes the section names as breadcrumbs.
                root(): PageTree.Root {
                    const pages = new Map<string, { path: string; data: PageMeta }>();
                    for (const path of this.storage.getFiles()) {
                        const file = this.storage.read(path);
                        if (file?.format === "page") pages.set(file.slugs.join("/"), { path, data: file.data });
                    }
                    return {
                        name: siteName,
                        children: resolveSidebar((slug) => pages.get(slug)).flatMap((section): PageTree.Node[] => [
                            { type: "separator", name: section.title },
                            ...section.docs.map(treeNode),
                        ]),
                    };
                },
            },
        ],
    },
});

export type DocPage = InferPageType<typeof source>;

/** A page, or a folder whose index is the page when it has nested pages. */
function treeNode(doc: DocEntry<{ path: string; data: PageMeta }>): PageTree.Item | PageTree.Folder {
    const item: PageTree.Item = {
        type: "page",
        name: doc.name,
        description: doc.description,
        url: docsUrl(doc.slug),
        $ref: doc.page.path,
    };
    if (doc.pages.length === 0) return item;
    return { type: "folder", name: doc.name, index: item, children: doc.pages.map(treeNode), defaultOpen: true };
}

/** Frontmatter after remarkDocs. */
interface PageMeta {
    title?: string;
    description?: string;
}

checkSidebar(source.getPages().map((page) => page.slugs.join("/")));

export function getDoc(slug: string): DocPage | undefined {
    return source.getPage(slug ? slug.split("/") : []);
}

/** Title and description from frontmatter or remarkDocs; `lead` keeps the line breaks of the description. */
export function pageInfo(page: { data: PageMeta }): { title: string; description: string; lead: string } {
    const lead = page.data.description ?? "";
    return { title: page.data.title ?? "", description: lead.replace(/\s*\n\s*/g, " "), lead };
}

interface DocEntry<T> {
    slug: string;
    /** The sidebar name: the page title unless `sidebar.ts` shortens it. */
    name: string;
    title: string;
    description: string;
    page: T;
    /** Nested entries. */
    pages: DocEntry<T>[];
}

/** The only walk of `sidebar.ts`; `find` resolves a slug to its page. */
function resolveSidebar<T extends { data: PageMeta }>(
    find: (slug: string) => T | undefined,
): { title: string; docs: DocEntry<T>[] }[] {
    const resolve = (entries: readonly SidebarPage[]): DocEntry<T>[] =>
        entries.flatMap((entry) => {
            const page = find(entry.slug);
            // checkSidebar reports it.
            if (!page) return [];
            const { title, description } = pageInfo(page);
            const pages = resolve(entry.pages ?? []);
            return [{ slug: entry.slug, name: entry.title ?? title, title, description, page, pages }];
        });
    return sidebar.map((section) => ({ title: section.title, docs: resolve(section.pages) }));
}

/** Docs by sidebar section; nested pages stay under their parent. */
export function docSections(): { title: string; docs: DocEntry<DocPage>[] }[] {
    return resolveSidebar(getDoc);
}

/** Docs in sidebar order, nested ones after their parent. */
export function orderedDocs(): DocEntry<DocPage>[] {
    return docSections().flatMap((section) => flattenPages(section.docs));
}

/** The serializable navigation of the header and sidebar. */
export function docsNav(): NavSection[] {
    return docSections().map((section) => ({
        title: section.title,
        pages: section.docs.map(navPage),
    }));
}

function navPage({ slug, name, description, pages }: DocEntry<DocPage>): NavPage {
    return { slug, name, description, pages: pages.map(navPage) };
}

/** Processed Markdown with a title and the page URL. */
async function renderMarkdown(page: DocPage): Promise<string> {
    const slug = page.slugs.join("/");
    return `# ${pageInfo(page).title}\n\nURL: ${siteUrl}${docsUrl(slug)}\n\n${await page.data.getText("processed")}`;
}

export const docsLlms = llms(source, { renderPage: renderMarkdown });

/** Sections of `llms.txt`, linking the `.md` of each page. */
export async function llmsSections(): Promise<{ title: string; list: string }[]> {
    return Promise.all(
        docSections().map(async (section) => ({
            title: section.title,
            list: (
                await Promise.all(
                    flattenPages(section.docs).map((doc) =>
                        docsLlms.indexNode({
                            type: "page",
                            name: doc.title,
                            description: doc.description,
                            url: `${siteUrl}${markdownUrl(doc.slug)}`,
                        }),
                    ),
                )
            ).join("\n"),
        })),
    );
}
