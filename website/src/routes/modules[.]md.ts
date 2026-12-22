import { createFileRoute } from "@tanstack/react-router";

import { markdownResponse } from "@/lib/http";

export const Route = createFileRoute("/modules.md")({
    server: {
        handlers: {
            GET: async () => {
                const { catalogMarkdown, loadCatalog } = await import("@/lib/modules/catalog");
                return markdownResponse(catalogMarkdown(loadCatalog()));
            },
        },
    },
});
