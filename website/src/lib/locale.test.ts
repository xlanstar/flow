import { describe, expect, test } from "bun:test";

import { localeOf, localizePath, preferredLocale, stripLocale } from "./locale";

test.each([
    ["/", "en", "/"],
    ["/docs/cli", "en", "/docs/cli"],
    ["/zh-TW", "zh-TW", "/"],
    ["/zh-TW/", "zh-TW", "/"],
    ["/zh-TW/docs/cli", "zh-TW", "/docs/cli"],
    // Only a whole segment is a prefix, and the default has none.
    ["/zh-TWO", "en", "/zh-TWO"],
    ["/en/docs", "en", "/en/docs"],
] as const)("%s is %s of %s", (path, locale, internal) => {
    expect(localeOf(path)).toBe(locale);
    expect(stripLocale(path)).toBe(internal);
});

test("localizePath", () => {
    expect(localizePath("/", "zh-TW")).toBe("/zh-TW");
    expect(localizePath("/docs", "zh-TW")).toBe("/zh-TW/docs");
    expect(localizePath("/docs", "en")).toBe("/docs");
});

describe("preferredLocale", () => {
    test.each([
        [null, "en"],
        ["", "en"],
        ["*", "en"],
        ["zh-TW,zh;q=0.9,en;q=0.8", "zh-TW"],
        ["zh-Hant-HK", "zh-TW"],
        ["zh-CN", "zh-TW"],
        ["en-US,en;q=0.9,zh-TW;q=0.8", "en"],
        // Out of order, unknown, and refused languages.
        ["en;q=0.5, zh;q=0.8", "zh-TW"],
        ["fr-FR,fr;q=0.9,zh;q=0.8,en;q=0.7", "zh-TW"],
        ["ja", "en"],
        ["zh;q=0, en;q=0.1", "en"],
    ] as const)("Accept-Language %p → %s", (header, locale) => {
        expect(preferredLocale(null, header)).toBe(locale);
    });

    test("the cookie wins, unless it is not a locale", () => {
        expect(preferredLocale("theme=dark; locale=en", "zh-TW")).toBe("en");
        expect(preferredLocale("locale=zh-TW", "en")).toBe("zh-TW");
        expect(preferredLocale("locale=xx", "zh-TW")).toBe("zh-TW");
    });
});
