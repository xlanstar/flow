import { flattenPages } from "./sidebar";

/** Docs navigation, from `sidebar.ts` with page titles; serializable for loaders. */
export interface NavPage {
    slug: string;
    name: string;
    description: string;
    /** Nested pages; empty for a leaf. */
    pages: NavPage[];
}

export interface NavSection {
    title: string;
    pages: NavPage[];
}

/** Every page of `nav` in reading order, nested ones included. */
export function navPages(nav: readonly NavSection[]): NavPage[] {
    return nav.flatMap((section) => flattenPages(section.pages));
}

export function neighbours(nav: readonly NavSection[], slug: string): { previous?: NavPage; next?: NavPage } {
    const pages = navPages(nav);
    const index = pages.findIndex((page) => page.slug === slug);
    if (index === -1) return {};
    return { previous: pages[index - 1], next: pages[index + 1] };
}
