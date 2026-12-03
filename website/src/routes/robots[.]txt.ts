import { createFileRoute } from "@tanstack/react-router";

import { textResponse } from "@/lib/http";
import { siteUrl } from "@/lib/site";
import { sitemapUrl } from "@/lib/urls";

export const Route = createFileRoute("/robots.txt")({
    server: {
        handlers: {
            GET: () => textResponse(`User-agent: *\nAllow: /\n\nSitemap: ${siteUrl}${sitemapUrl}\n`),
        },
    },
});
