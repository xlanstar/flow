// Markdown negotiation and headers for static assets (DESIGN.md §8, §10.3).
import { isMarkdownPreferred } from "fumadocs-core/negotiation";

import { markdownType, plainTextType } from "./src/lib/http";
import { alternateMarkdown, isTextFile } from "./src/lib/urls";

interface Env {
    ASSETS: { fetch(input: Request | URL | string, init?: RequestInit): Promise<Response> };
}

function withHeaders(response: Response, headers: Record<string, string>): Response {
    const out = new Response(response.body, response);
    for (const [name, value] of Object.entries(headers)) {
        if (name === "Vary") out.headers.append(name, value);
        else out.headers.set(name, value);
    }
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

        const markdown = alternateMarkdown(path);
        if (markdown && isMarkdownPreferred(request)) {
            const response = await env.ASSETS.fetch(new URL(markdown, url), { headers: request.headers });
            if (response.ok) return withHeaders(response, { "Content-Type": markdownType, Vary: "Accept" });
        }

        const response = await env.ASSETS.fetch(request);
        if (!markdown) return response;
        return withHeaders(response, { Vary: "Accept", Link: `<${markdown}>; rel="alternate"; type="text/markdown"` });
    },
};
