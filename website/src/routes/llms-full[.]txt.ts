import { createFileRoute } from "@tanstack/react-router";

import { textResponse } from "@/lib/http";

export const Route = createFileRoute("/llms-full.txt")({
    server: {
        handlers: {
            GET: async () => {
                const { docsLlms, orderedDocs } = await import("@/lib/source");
                const pages = await Promise.all(orderedDocs().map(({ page }) => docsLlms.page(page)));
                return textResponse(`${pages.map((page) => page.trim()).join("\n\n---\n\n")}\n`);
            },
        },
    },
});
