import { createFileRoute } from "@tanstack/react-router";

import { markdownResponse } from "@/lib/http";
import { siteUrl } from "@/lib/site";
import { docsUrl, modulesUrl } from "@/lib/urls";

export const Route = createFileRoute("/modules.md")({
    server: {
        handlers: {
            GET: async () => {
                const [{ loadCatalog }, { catalogMarkdown }] = await Promise.all([
                    import("@/lib/modules/load"),
                    import("@/lib/modules/catalog"),
                ]);
                const submit = `${siteUrl}${docsUrl("module-sdk")}#community-modules`;
                return markdownResponse(catalogMarkdown(loadCatalog(), `${siteUrl}${modulesUrl}`, submit));
            },
        },
    },
});
