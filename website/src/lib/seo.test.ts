import { expect, test } from "bun:test";

import { pageHead } from "./seo";
import { siteUrl } from "./site";

type Options = Partial<Parameters<typeof pageHead>[0]>;

const head = (options: Options = {}) =>
    pageHead({ locale: "en", title: "Modules", description: "Text", path: "/modules", ...options });
const meta = (key: string, options?: Options) =>
    head(options).meta.find(
        (tag) => ("property" in tag && tag.property === key) || ("name" in tag && tag.name === key),
    );
const links = (options?: Options) =>
    head(options).links.map((link) => [("hrefLang" in link && link.hrefLang) || link.rel, link.href]);

test("X card mirrors Open Graph", () => {
    expect(meta("twitter:card")?.content).toBe("summary_large_image");
    for (const key of ["title", "description", "image", "image:alt"]) {
        expect(meta(`twitter:${key}`)?.content).toBe(meta(`og:${key}`)!.content);
    }
    expect(meta("twitter:title")?.content).toBe("Modules · Flow");
    expect(meta("twitter:image")?.content).toBe(`${siteUrl}/og.png`);
});

test("og:image declares its size", () => {
    expect(meta("og:image:width")?.content).toBe("1200");
    expect(meta("og:image:height")?.content).toBe("630");
});

test("a translated page names its versions", () => {
    const alternates = [
        ["en", `${siteUrl}/modules`],
        ["zh-Hant", `${siteUrl}/zh-TW/modules`],
        ["x-default", `${siteUrl}/modules`],
    ];
    expect(links()).toEqual([["canonical", `${siteUrl}/modules`], ...alternates]);
    expect(links({ locale: "zh-TW" })).toEqual([["canonical", `${siteUrl}/zh-TW/modules`], ...alternates]);
    expect(meta("og:image", { locale: "zh-TW" })?.content).toBe(`${siteUrl}/og-zh-TW.png`);
});

test("a page in English at every locale has one canonical URL", () => {
    expect(links({ locale: "zh-TW", translated: false })).toEqual([["canonical", `${siteUrl}/modules`]]);
    expect(meta("og:locale", { locale: "zh-TW", translated: false })?.content).toBe("en_US");
});
