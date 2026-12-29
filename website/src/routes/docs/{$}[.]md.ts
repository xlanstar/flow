import { createFileRoute } from "@tanstack/react-router";

import { markdownResponse, textResponse } from "@/lib/http";
import { docsIntro, siteUrl } from "@/lib/site";
import { docsUrl, markdownUrl, slugFromMarkdown } from "@/lib/urls";

export const Route = createFileRoute("/docs/{$}.md")({
    server: {
        handlers: {
            GET: async ({ params }) => {
                const { docsLlms, getDoc, llmsSections } = await import("@/lib/source");
                const slug = slugFromMarkdown(`${params._splat ?? "index"}.md`);
                if (slug === "") {
                    const sections = await llmsSections();
                    const body = [
                        "# Documentation",
                        "",
                        `URL: ${siteUrl}${docsUrl("")}`,
                        "",
                        docsIntro,
                        ...sections.flatMap((section) => ["", `## ${section.title}`, "", section.list]),
                    ];
                    return markdownResponse(`${body.join("\n")}\n`);
                }
                const page = slug === undefined ? undefined : getDoc(slug);
                if (!page) return textResponse(`Not found. See ${siteUrl}${markdownUrl("")}\n`);
                return markdownResponse(await docsLlms.page(page));
            },
        },
    },
});
