import { createFileRoute } from "@tanstack/react-router";

import { textResponse } from "@/lib/http";
import { siteUrl } from "@/lib/site";
import { benchmarkUrl, docsUrl, modulesUrl } from "@/lib/urls";

export const Route = createFileRoute("/sitemap.xml")({
    server: {
        handlers: {
            GET: async () => {
                const { orderedDocs } = await import("@/lib/source");
                const paths = [
                    "/",
                    docsUrl(""),
                    ...orderedDocs().map(({ slug }) => docsUrl(slug)),
                    benchmarkUrl,
                    modulesUrl,
                ];
                const urls = paths.map((path) => `  <url><loc>${siteUrl}${path === "/" ? "" : path}</loc></url>`);
                return textResponse(
                    `<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n${urls.join("\n")}\n</urlset>\n`,
                    "application/xml; charset=utf-8",
                );
            },
        },
    },
});
