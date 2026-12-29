// Language and Markdown negotiation, and headers for static assets (DESIGN.md §8, §10.3, §11).
import { isMarkdownPreferred } from "fumadocs-core/negotiation";

import { markdownType, plainTextType } from "./src/lib/http";
import { defaultLocale, localeOf, localizePath, preferredLocale, stripLocale } from "./src/lib/locale";
import { alternateMarkdown, isTextFile } from "./src/lib/urls";

interface Env {
    ASSETS: { fetch(input: Request | URL | string, init?: RequestInit): Promise<Response> };
}

function withHeaders(response: Response, headers: Record<string, string>, vary: readonly string[] = []): Response {
    const out = new Response(response.body, response);
    for (const [name, value] of Object.entries(headers)) out.headers.set(name, value);
    for (const name of vary) out.headers.append("Vary", name);
    return out;
}

export default {
    async fetch(request: Request, env: Env): Promise<Response> {
        const url = new URL(request.url);
        const path = url.pathname;

        if (isTextFile(path)) {
            const response = await env.ASSETS.fetch(request);
            if (!response.ok) return response;
            return withHeaders(response, { "Content-Type": path.endsWith(".md") ? markdownType : plainTextType });
        }

        // The Markdown is in English, so every locale of a page has the same.
        const markdown = alternateMarkdown(stripLocale(path));
        if (markdown && isMarkdownPreferred(request)) {
            const response = await env.ASSETS.fetch(new URL(markdown, url), { headers: request.headers });
            if (response.ok) return withHeaders(response, { "Content-Type": markdownType }, ["Accept"]);
        }

        // Only an unprefixed page has its language chosen; a prefix is the visitor's or a link's choice.
        const chooses = localeOf(path) === defaultLocale && (path === "/" || markdown !== undefined);
        const vary = [...(markdown ? ["Accept"] : []), ...(chooses ? ["Accept-Language", "Cookie"] : [])];
        if (chooses) {
            const locale = preferredLocale(request.headers.get("Cookie"), request.headers.get("Accept-Language"));
            if (locale !== defaultLocale) {
                const location = `${localizePath(path, locale)}${url.search}`;
                return new Response(null, {
                    status: 302,
                    headers: { Location: location, "Cache-Control": "private, no-store", Vary: vary.join(", ") },
                });
            }
        }

        const response = await env.ASSETS.fetch(request);
        const link = markdown && `<${markdown}>; rel="alternate"; type="text/markdown"`;
        return vary.length > 0 ? withHeaders(response, link ? { Link: link } : {}, vary) : response;
    },
};
