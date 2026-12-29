// The site's languages and their URLs (DESIGN.md §11). Also read by the Worker, lingui.config.ts and vite.config.ts,
// so no Lingui import here.

/** The first is the default: its pages have no prefix, and its text is the source of the catalogs in `src/locales/`. */
export const locales = ["en", "zh-TW"] as const;
export type Locale = (typeof locales)[number];
export const defaultLocale: Locale = "en";

/** Each language by its own name, for the language links. */
export const localeNames: Record<Locale, string> = { en: "English", "zh-TW": "繁體中文" };

/** `<html lang>` and `hreflang`: the script matters for Chinese, the region does not. */
export const htmlLang: Record<Locale, string> = { en: "en", "zh-TW": "zh-Hant" };

/** The language tags a browser may send for each locale, by primary subtag. */
const languages: Record<string, Locale> = { en: "en", zh: "zh-TW" };

/** The visitor's own choice; it wins over the browser's languages. */
export const localeCookie = "locale";

function prefixOf(pathname: string): Locale | undefined {
    const segment = pathname.split("/", 2)[1];
    return locales.find((locale) => locale !== defaultLocale && locale === segment);
}

export function localeOf(pathname: string): Locale {
    return prefixOf(pathname) ?? defaultLocale;
}

/** `/zh-TW/docs` → `/docs`, the path the routes know. */
export function stripLocale(pathname: string): string {
    const prefix = prefixOf(pathname);
    return prefix ? pathname.slice(prefix.length + 1) || "/" : pathname;
}

/** `/docs` → `/zh-TW/docs`; `/` → `/zh-TW`. Takes a path without a prefix. */
export function localizePath(pathname: string, locale: Locale): string {
    if (locale === defaultLocale) return pathname;
    return pathname === "/" ? `/${locale}` : `/${locale}${pathname}`;
}

/** The locale of a request: the cookie, else the first of the browser's languages the site has, else the default. */
export function preferredLocale(cookie: string | null, acceptLanguage: string | null): Locale {
    const chosen = cookie
        ?.split(";")
        .map((pair) => pair.trim().split("="))
        .find(([name]) => name === localeCookie)?.[1];
    const known = locales.find((locale) => locale === chosen);
    if (known) return known;
    const accepted = (acceptLanguage ?? "")
        .split(",")
        .map((entry) => {
            const [tag = "", ...parameters] = entry.split(";").map((part) => part.trim());
            const quality = parameters.find((parameter) => parameter.startsWith("q="));
            return { tag: tag.toLowerCase(), quality: quality ? Number(quality.slice(2)) : 1 };
        })
        .filter(({ quality }) => quality > 0)
        // Stable, so equal qualities keep the browser's order.
        .sort((a, b) => b.quality - a.quality);
    for (const { tag } of accepted) {
        const locale = languages[tag.split("-", 1)[0]!];
        if (locale) return locale;
    }
    return defaultLocale;
}
