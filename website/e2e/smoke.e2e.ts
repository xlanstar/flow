// Smoke tests of the built site (DESIGN.md §10.6): every page renders without errors, and the Worker,
// headers, and AI-facing files behave as specified.
import { expect, type Page, test } from "@playwright/test";

import { siteUrl } from "../src/lib/site";

/** Paths of `sitemap.xml`: every page, with the docs in English only. */
async function sitemapPaths(page: Page): Promise<string[]> {
    const xml = await (await page.request.get("/sitemap.xml")).text();
    return [...xml.matchAll(/<loc>([^<]+)<\/loc>/g)].map(([, loc]) => loc!.slice(siteUrl.length) || "/");
}

/** Console errors and uncaught exceptions of `page`. */
function collectErrors(page: Page): string[] {
    const errors: string[] = [];
    page.on("console", (message) => {
        if (message.type() === "error") errors.push(message.text());
    });
    page.on("pageerror", (error) => errors.push(String(error)));
    return errors;
}

test("every page renders without errors", async ({ page }) => {
    const errors = collectErrors(page);
    // Two docs with the other locale's controls: one with charts, one with diagrams.
    const paths = [
        ...(await sitemapPaths(page)),
        "/zh-TW/docs",
        "/zh-TW/docs/compete",
        "/zh-TW/docs/architecture/rendering",
    ];
    expect(paths.length).toBeGreaterThan(6);
    for (const path of paths) {
        await test.step(path, async () => {
            const response = await page.goto(path, { waitUntil: "networkidle" });
            expect(response?.status()).toBe(200);
            await expect(page.locator("h1").first()).toBeVisible();

            // Diagrams render as SVG, not the source fallback.
            for (const figure of await page.locator('[data-slot="mermaid"]').all()) {
                await figure.scrollIntoViewIfNeeded();
                await expect(figure.locator("svg").first()).toBeVisible({ timeout: 15_000 });
            }
            // Charts (§4.7) render their chart tab, with the table one tab away.
            for (const figure of await page.locator('[data-slot="chart"]').all()) {
                await expect(
                    figure.getByRole("tab", { name: path.startsWith("/zh-TW") ? "圖表" : "Chart" }),
                ).toHaveAttribute("aria-selected", "true");
                await expect(figure.locator("table")).toBeAttached();
            }
            // Mermaid draws nothing outside the figures.
            await expect(page.locator('body > [id*="mermaid-"]')).toHaveCount(0);
            expect(errors, `console errors on ${path}`).toEqual([]);
        });
    }
});

test("benchmark charts load their series", async ({ page }) => {
    const errors = collectErrors(page);
    const series = page.waitForResponse((response) => /\/benchmark\/[^/]+\/[^/]+\.json$/.test(response.url()));
    await page.goto("/benchmark");
    expect((await series).status()).toBe(200);
    const firstCard = page.locator('section[aria-labelledby^="test-"] li').first();
    await firstCard.scrollIntoViewIfNeeded();
    await expect(firstCard.locator("svg path").first()).toBeAttached({ timeout: 15_000 });
    expect(errors).toEqual([]);
});

test("Micro table expands a test to its charts", async ({ page }) => {
    const errors = collectErrors(page);
    await page.goto("/benchmark?target=Micro");
    const toggle = page.locator("table button[aria-expanded]").first();
    await toggle.click();
    await expect(toggle).toHaveAttribute("aria-expanded", "true");
    await expect(page.locator("table li svg path").first()).toBeAttached({ timeout: 15_000 });
    expect(errors).toEqual([]);
});

test("Playback summary links to a series card", async ({ page }) => {
    const errors = collectErrors(page);
    await page.goto("/benchmark?target=Playback");
    const summary = page.locator('section[aria-labelledby="regressions"]');
    await expect(summary).toBeVisible({ timeout: 15_000 });
    const link = summary.locator("a").first();
    if ((await link.count()) > 0) {
        const href = await link.getAttribute("href");
        await link.click();
        await expect(page.locator(href!)).toBeInViewport();
    }
    expect(errors).toEqual([]);
});

test("Size shows the composition and sortable tables", async ({ page }) => {
    const errors = collectErrors(page);
    await page.goto("/benchmark?target=Size");
    await expect(page.locator("#size-composition")).toBeVisible({ timeout: 15_000 });
    // Prerendered with the default target selected.
    await expect(page.getByRole("tab", { selected: true })).toHaveText("Size");
    const sort = page.getByRole("button", { name: "From previous" }).first();
    await sort.click();
    await expect(page.locator('th[aria-sort="descending"]').first()).toContainText("From previous");
    expect(errors).toEqual([]);
});

test("search finds identifiers and words", async ({ page }) => {
    await page.goto("/docs");
    await page.getByRole("button", { name: /Search docs/ }).click();
    const input = page.getByRole("combobox", { name: "Search docs" });
    for (const term of ["IOSurface", "decoder"]) {
        await input.fill(term);
        await expect(page.getByRole("option").first()).toBeVisible({ timeout: 15_000 });
    }
});

test("the Hero's mark plays and pauses it", async ({ page }) => {
    await page.goto("/");
    const timecode = page.locator("[data-timecode=start]");
    await expect(timecode).not.toHaveText("00:00:00:00");
    await page.getByRole("button", { name: "Pause animation" }).click();
    await expect(page.getByRole("button", { name: "Play animation" })).toBeVisible();
    const paused = await timecode.textContent();
    await page.waitForTimeout(300);
    await expect(timecode).toHaveText(paused!);
    // The choice survives a reload, which starts from the first frame.
    await page.reload();
    await expect(page.getByRole("button", { name: "Play animation" })).toBeVisible();
    await expect(timecode).toHaveText("00:00:00:00");
});

test("the Hero starts paused under reduced motion", async ({ page }) => {
    await page.emulateMedia({ reducedMotion: "reduce" });
    await page.goto("/");
    await expect(page.getByRole("button", { name: "Play animation" })).toBeVisible();
    await page.waitForTimeout(300);
    await expect(page.locator("[data-timecode=start]")).toHaveText("00:00:00:00");
});

test("home sections reveal once in view", async ({ page }) => {
    await page.goto("/");
    const sections = page.locator("[data-reveal]");
    await expect(sections.first()).toHaveAttribute("data-reveal", "waiting");
    // Off screen, every animation holds at its first frame.
    await page.waitForTimeout(500);
    const held = () =>
        page.evaluate(() =>
            [...document.querySelectorAll("[data-reveal=waiting] *")]
                .flatMap((el) => el.getAnimations())
                .map((a) => `${a.playState} ${a.currentTime}`),
        );
    const before = await held();
    expect(before.length).toBeGreaterThan(0);
    expect(before.every((a) => a === "paused 0")).toBe(true);
    for (const section of await sections.all()) {
        await section.scrollIntoViewIfNeeded();
        await expect(section).toHaveAttribute("data-reveal", "entered");
    }
});

test("home sections stay still under reduced motion", async ({ page }) => {
    await page.emulateMedia({ reducedMotion: "reduce" });
    await page.goto("/");
    await page.locator("#progress").scrollIntoViewIfNeeded();
    const animated = await page.evaluate(
        () =>
            [...document.querySelectorAll("[data-reveal] *")].filter(
                (el) => getComputedStyle(el).animationName !== "none",
            ).length,
    );
    expect(animated).toBe(0);
});

test("the pipeline simulation runs only on screen and pauses", async ({ page }) => {
    await page.goto("/");
    const shown = page.locator('[data-stat="shown"]');
    const initial = await shown.textContent();
    await page.waitForTimeout(500);
    await expect(shown).toHaveText(initial!);
    await page.locator("#pipeline").scrollIntoViewIfNeeded();
    await expect(shown).not.toHaveText(initial!);
    await page.getByRole("button", { name: "Pause simulation" }).click();
    const paused = await shown.textContent();
    // Longer than a frame of the slowed-down 24p.
    await page.waitForTimeout(600);
    await expect(shown).toHaveText(paused!);
});

test("pipeline surfaces move in straight lines", async ({ page }) => {
    await page.goto("/");
    await page.locator("#pipeline").scrollIntoViewIfNeeded();
    // Each surface's position and opacity, every frame for four seconds.
    const tracks = await page.evaluate(
        () =>
            new Promise<number[][][]>((resolve) => {
                const surfaces = [...document.querySelectorAll<SVGGElement>("[data-surface]")];
                const samples: number[][][] = surfaces.map(() => []);
                const start = performance.now();
                const sample = () => {
                    surfaces.forEach((surface, i) => {
                        const [, x, y] = /translate\(([-\d.]+)px, ([-\d.]+)px\)/.exec(surface.style.transform)!;
                        samples[i]!.push([Number(x), Number(y), Number(surface.style.opacity)]);
                    });
                    if (performance.now() - start < 4000) requestAnimationFrame(sample);
                    else resolve(samples);
                };
                requestAnimationFrame(sample);
            }),
    );
    // A visible surface moves in straight legs: it finishes one before the next, and one leaving the screen fades
    // instead of flying back.
    let moves = 0;
    for (const track of tracks) {
        // A corner between legs turns once or twice, between two samples, and the next corner may turn back; an arc
        // keeps turning the same way. Signed: a streak of turns one way.
        let turning = 0;
        for (let i = 2; i < track.length; i++) {
            const [a, b, c] = [track[i - 2]!, track[i - 1]!, track[i]!];
            const [dx1, dy1, dx2, dy2] = [b[0]! - a[0]!, b[1]! - a[1]!, c[0]! - b[0]!, c[1]! - b[1]!];
            const [l1, l2] = [Math.hypot(dx1, dy1), Math.hypot(dx2, dy2)];
            if (b[2]! < 0.05 || l1 < 2 || l2 < 2) {
                turning = 0;
                continue;
            }
            moves++;
            const way = Math.sign(dx1 * dy2 - dy1 * dx2);
            const turned = (dx1 * dx2 + dy1 * dy2) / (l1 * l2) < 0.9998;
            turning = !turned ? 0 : Math.sign(turning) === way ? turning + way : way;
            expect(Math.abs(turning)).toBeLessThan(3);
        }
    }
    expect(moves).toBeGreaterThan(20);
});

test("the pipeline simulation starts paused under reduced motion", async ({ page }) => {
    await page.emulateMedia({ reducedMotion: "reduce" });
    await page.goto("/");
    await page.locator("#pipeline").scrollIntoViewIfNeeded();
    await expect(page.getByRole("button", { name: "Play simulation" })).toBeVisible();
    const shown = page.locator('[data-stat="shown"]');
    const initial = await shown.textContent();
    await page.waitForTimeout(600);
    await expect(shown).toHaveText(initial!);
});

test("404 page", async ({ page }) => {
    for (const [path, title] of [
        ["/no-such-page", "Page not found"],
        // A path that matches a route.
        ["/docs/no-such-page", "Page not found"],
        ["/zh-TW/no-such-page", "找不到頁面"],
    ] as const) {
        const response = await page.goto(path);
        expect(response?.status()).toBe(404);
        await expect(page).toHaveTitle(`${title} · Flow`);
        await page.waitForLoadState("networkidle");
        await expect(page.locator("h1")).toHaveText([title]);
        // 404.html is prerendered at /404, but the links are those of the missing page.
        const other = path.startsWith("/zh-TW") ? path.slice("/zh-TW".length) : `/zh-TW${path}`;
        await expect(page.locator("header a[hreflang]")).toHaveAttribute("href", other);
    }
    await page.goto("/docs/no-such-page");
    const docs = page.getByRole("navigation", { name: "Main" }).getByRole("link", { name: "Docs" });
    await expect(docs).toHaveAttribute("aria-current", "page");
    await docs.click();
    await expect(page.locator("h1")).toHaveText(["Documentation"]);
    await expect(docs).toHaveAttribute("aria-current", "page");
});

test("the sidebar follows navigation from a URL with a query", async ({ page }) => {
    await page.goto("/docs/cli?utm_source=x", { waitUntil: "networkidle" });
    const sidebar = page.getByRole("navigation", { name: "Docs", exact: true });
    const current = sidebar.locator('[aria-current="page"]');
    await expect(current).toHaveText(["Command line"]);
    await sidebar.getByRole("link", { name: "MCP" }).click();
    await expect(page.locator("h1")).toHaveText(["MCP"]);
    await expect(current).toHaveText(["MCP"]);
});

test.describe("languages", () => {
    test.describe("a browser in Chinese", () => {
        test.use({ locale: "zh-TW" });

        test("gets Chinese pages, and keeps the language it chooses", async ({ page, baseURL }) => {
            const errors = collectErrors(page);
            await page.goto("/benchmark?target=Size");
            await expect(page).toHaveURL(`${baseURL}/zh-TW/benchmark?target=Size`);
            await expect(page.locator("html")).toHaveAttribute("lang", "zh-Hant");
            await expect(page.locator("#size-composition")).toHaveText("組成", { timeout: 15_000 });

            // Client navigation and search stay in the language.
            await page.getByRole("navigation", { name: "主要" }).getByRole("link", { name: "文件" }).click();
            await expect(page).toHaveURL(`${baseURL}/zh-TW/docs`);
            await page.getByRole("button", { name: /搜尋文件/ }).click();
            await page.getByRole("combobox", { name: "搜尋文件" }).fill("IOSurface");
            await page.getByRole("option").first().click({ timeout: 15_000 });
            await expect(page).toHaveURL(new RegExp(`^${baseURL}/zh-TW/docs/.`));

            // The choice wins over the browser's language from then on, and keeps the page.
            await page.goto("/zh-TW/benchmark?target=Size");
            await page.getByRole("link", { name: "English" }).click();
            await expect(page).toHaveURL(`${baseURL}/benchmark?target=Size`);
            await expect(page.locator("html")).toHaveAttribute("lang", "en");
            await page.goto("/");
            await expect(page).toHaveURL(`${baseURL}/`);
            expect(errors).toEqual([]);
        });
    });

    test("a browser in English gets English pages, and may open Chinese ones", async ({ page, baseURL }) => {
        await page.goto("/");
        await expect(page).toHaveURL(`${baseURL}/`);
        await expect(page.locator("html")).toHaveAttribute("lang", "en");
        await page.getByRole("link", { name: "繁體中文" }).click();
        await expect(page).toHaveURL(`${baseURL}/zh-TW`);
        await expect(page.locator("#progress")).toHaveText("未完待續。");
        await page.goto("/");
        await expect(page).toHaveURL(`${baseURL}/zh-TW`);
    });
});

test.describe("HTTP", () => {
    // Response checks only; one theme is enough.
    test.skip(({ colorScheme }) => colorScheme === "dark");

    test("Markdown and text files have their content types", async ({ request, page }) => {
        const docs = (await sitemapPaths(page)).filter((path) => path.startsWith("/docs"));
        const markdown = docs.map((path) => (path === "/docs" ? "/docs/index.md" : `${path}.md`));
        for (const path of [...markdown, "/benchmark.md", "/modules.md"]) {
            const response = await request.get(path);
            expect(response.status(), path).toBe(200);
            expect(response.headers()["content-type"], path).toBe("text/markdown; charset=utf-8");
            expect(await response.text(), path).toMatch(/^# .+\n\nURL: https:\/\//);
        }
        for (const path of ["/llms.txt", "/llms-full.txt", "/robots.txt"]) {
            const response = await request.get(path);
            expect(response.headers()["content-type"], path).toBe("text/plain; charset=utf-8");
        }
        expect((await request.get("/sitemap.xml")).headers()["content-type"]).toMatch(/^application\/xml/);
        expect(JSON.parse(await (await request.get("/api/search.json")).text())).toBeTruthy();
        // Flow's Modules page reads it, revalidating by its ETag.
        const catalog = await request.get("/modules.json");
        expect(catalog.headers()["content-type"]).toMatch(/^application\/json/);
        expect(catalog.headers()["etag"]).toBeTruthy();
        expect(Array.isArray(JSON.parse(await catalog.text()).modules)).toBe(true);
    });

    test("Accept: text/markdown returns the Markdown version", async ({ request }) => {
        const markdown = await request.get("/docs/architecture", { headers: { Accept: "text/markdown" } });
        expect(markdown.headers()["content-type"]).toBe("text/markdown; charset=utf-8");
        expect(markdown.headers()["vary"]).toContain("Accept");
        expect(await markdown.text()).toBe(await (await request.get("/docs/architecture.md")).text());

        const html = await request.get("/docs/architecture", {
            headers: { Accept: "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8" },
        });
        expect(html.headers()["content-type"]).toContain("text/html");
        expect(html.headers()["vary"]).toContain("Accept");
        expect(html.headers()["link"]).toBe('</docs/architecture.md>; rel="alternate"; type="text/markdown"');
    });

    test("the old compete page redirects to the docs", async ({ request }) => {
        for (const [from, to] of [
            ["/benchmark/compete", "/docs/compete"],
            ["/benchmark/compete.md", "/docs/compete.md"],
        ]) {
            const response = await request.get(from!, { maxRedirects: 0 });
            expect(response.status(), from).toBe(301);
            expect(response.headers()["location"], from).toBe(to);
        }
    });

    test("caching and security headers", async ({ request, page }) => {
        await page.goto("/");
        const script = await page.locator('script[type="module"][src^="/assets/"]').first().getAttribute("src");
        const asset = await request.get(script!);
        expect(asset.headers()["cache-control"]).toBe("public, max-age=31536000, immutable");

        for (const path of ["/", "/docs/architecture", "/docs/architecture.md"]) {
            const headers = (await request.get(path)).headers();
            expect(headers["cache-control"], path).not.toContain("immutable");
            expect(headers["x-content-type-options"], path).toBe("nosniff");
            expect(headers["content-security-policy"], path).toContain("frame-ancestors 'none'");
        }
    });
});
