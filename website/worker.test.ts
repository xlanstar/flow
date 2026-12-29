import { describe, expect, test } from "bun:test";

import { locales, localizePath } from "./src/lib/locale";
import {
    benchmarkMarkdownUrl,
    benchmarkUrl,
    llmsFullUrl,
    llmsUrl,
    modulesMarkdownUrl,
    modulesUrl,
} from "./src/lib/urls";
import worker from "./worker";

const markdownType = "text/markdown; charset=utf-8";
const browserAccept = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8";

/** ASSETS serving `files`; other paths are 404. Records the fetched paths. */
function assets(files: Record<string, { body: string; type: string; headers?: Record<string, string> }>) {
    const fetched: string[] = [];
    return {
        fetched,
        env: {
            ASSETS: {
                async fetch(input: Request | URL | string) {
                    const path = new URL(input instanceof Request ? input.url : input).pathname;
                    fetched.push(path);
                    const file = files[path];
                    if (!file)
                        return new Response("not found", { status: 404, headers: { "Content-Type": "text/html" } });
                    return new Response(file.body, { headers: { "Content-Type": file.type, ...file.headers } });
                },
            },
        },
    };
}

const files = {
    "/docs/architecture": { body: "<html>", type: "text/html; charset=utf-8", headers: { Vary: "Accept-Encoding" } },
    "/docs/architecture.md": { body: "# Architecture", type: "application/octet-stream" },
    "/docs/index.md": { body: "# 文件", type: "application/octet-stream" },
    "/benchmark.md": { body: "# Flow Benchmark", type: "application/octet-stream" },
    "/modules.md": { body: "# Community Modules", type: "application/octet-stream" },
    "/llms.txt": { body: "# Flow", type: "application/octet-stream" },
};

function get(path: string, accept = browserAccept, headers: Record<string, string> = {}) {
    return new Request(`https://flow.lanstar.dev${path}`, { headers: { Accept: accept, ...headers } });
}

describe("worker", () => {
    test("sets the content type of .md and llms files", async () => {
        const { env } = assets(files);
        const md = await worker.fetch(get("/docs/architecture.md"), env);
        expect(md.headers.get("Content-Type")).toBe(markdownType);
        const txt = await worker.fetch(get("/llms.txt"), env);
        expect(txt.headers.get("Content-Type")).toBe("text/plain; charset=utf-8");
    });

    test("passes missing .md files through", async () => {
        const { env } = assets(files);
        const response = await worker.fetch(get("/docs/missing.md"), env);
        expect(response.status).toBe(404);
    });

    test("serves Markdown when it is preferred", async () => {
        const { env, fetched } = assets(files);
        const response = await worker.fetch(get("/docs/architecture", "text/markdown"), env);
        expect(fetched).toEqual(["/docs/architecture.md"]);
        expect(response.headers.get("Content-Type")).toBe(markdownType);
        expect(response.headers.get("Vary")).toBe("Accept");
        expect(await response.text()).toBe("# Architecture");
    });

    test("maps /docs, the benchmark page and the modules page to their Markdown", async () => {
        const { env, fetched } = assets(files);
        await worker.fetch(get("/docs", "text/markdown"), env);
        await worker.fetch(get("/benchmark/", "text/markdown"), env);
        await worker.fetch(get("/modules", "text/markdown"), env);
        expect(fetched).toEqual(["/docs/index.md", "/benchmark.md", "/modules.md"]);
    });

    test("serves HTML to browsers with Vary and a Link to the Markdown", async () => {
        const { env, fetched } = assets(files);
        const response = await worker.fetch(get("/docs/architecture"), env);
        expect(fetched).toEqual(["/docs/architecture"]);
        expect(response.headers.get("Content-Type")).toBe("text/html; charset=utf-8");
        // Appended, so the existing Vary stays.
        expect(response.headers.get("Vary")).toBe("Accept-Encoding, Accept, Accept-Language, Cookie");
        expect(response.headers.get("Link")).toBe('</docs/architecture.md>; rel="alternate"; type="text/markdown"');
    });

    test("falls back to HTML when the Markdown is missing", async () => {
        const { env, fetched } = assets(files);
        const response = await worker.fetch(get("/docs/requirements", "text/markdown"), env);
        expect(fetched).toEqual(["/docs/requirements.md", "/docs/requirements"]);
        expect(response.status).toBe(404);
    });

    test("wrangler.jsonc routes every negotiated path to the Worker", async () => {
        const config = Bun.JSONC.parse(await Bun.file(`${import.meta.dir}/wrangler.jsonc`).text()) as {
            assets: { run_worker_first: string[] };
        };
        expect(config.assets.run_worker_first.toSorted()).toEqual(
            [
                // Pages whose language or format is negotiated; a prefixed home has neither.
                "/",
                ...locales.flatMap((locale) =>
                    ["/docs", "/docs/*", benchmarkUrl, modulesUrl].map((path) => localizePath(path, locale)),
                ),
                benchmarkMarkdownUrl,
                modulesMarkdownUrl,
                llmsUrl,
                llmsFullUrl,
            ].toSorted(),
        );
    });

    test("leaves pages without negotiation untouched", async () => {
        const { env } = assets({ "/zh-TW": { body: "<html>", type: "text/html" } });
        const response = await worker.fetch(get("/zh-TW", browserAccept, { "Accept-Language": "en" }), env);
        expect(response.status).toBe(200);
        expect(response.headers.get("Link")).toBeNull();
        expect(response.headers.get("Vary")).toBeNull();
    });

    test("sends an unprefixed page to the browser's language, keeping the query", async () => {
        const { env, fetched } = assets(files);
        for (const [path, location] of [
            ["/", "/zh-TW"],
            ["/docs/architecture", "/zh-TW/docs/architecture"],
            ["/benchmark?target=Size", "/zh-TW/benchmark?target=Size"],
        ] as const) {
            const response = await worker.fetch(get(path, browserAccept, { "Accept-Language": "zh-TW,en;q=0.8" }), env);
            expect(response.status).toBe(302);
            expect(response.headers.get("Location")).toBe(location);
            expect(response.headers.get("Cache-Control")).toBe("private, no-store");
            expect(response.headers.get("Vary")).toContain("Accept-Language, Cookie");
        }
        expect(fetched).toEqual([]);
    });

    test("the visitor's choice wins over the browser's language", async () => {
        const { env } = assets(files);
        const headers = { "Accept-Language": "zh-TW", Cookie: "locale=en" };
        expect((await worker.fetch(get("/docs/architecture", browserAccept, headers), env)).status).toBe(200);
    });

    test("Markdown is the same at every locale and never redirects", async () => {
        for (const path of ["/docs/architecture", "/zh-TW/docs/architecture"]) {
            const { env, fetched } = assets(files);
            const response = await worker.fetch(get(path, "text/markdown", { "Accept-Language": "zh-TW" }), env);
            expect(fetched).toEqual(["/docs/architecture.md"]);
            expect(await response.text()).toBe("# Architecture");
        }
    });
});
