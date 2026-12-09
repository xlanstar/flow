/** Frontmatter after remarkDocs. */
export interface PageMeta {
    title?: string;
    description?: string;
}

/** Title and description from frontmatter or remarkDocs; `lead` keeps the line breaks of the description. */
export function pageInfo(data: PageMeta): { title: string; description: string; lead: string } {
    const lead = data.description ?? "";
    return { title: data.title ?? "", description: lead.replace(/\s*\n\s*/g, " "), lead };
}
