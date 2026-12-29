import { createRouter } from "@tanstack/react-router";
import { createIsomorphicFn } from "@tanstack/react-start";
import { getRequestUrl } from "@tanstack/react-start/server";

import { NotFound } from "./components/site/not-found";
import { loadI18n } from "./lib/i18n";
import { localeOf, localizePath, stripLocale } from "./lib/locale";
import { routeTree } from "./routeTree.gen";

const currentPath = createIsomorphicFn()
    .server(() => getRequestUrl().pathname)
    .client(() => window.location.pathname);

/**
 * One router per locale: the URL's prefix picks it and stays for the router's life, so links to another locale load
 * the page (DESIGN.md §11). Routes, `Link` and `location` see paths without the prefix.
 */
export async function getRouter() {
    const locale = localeOf(currentPath());
    const i18n = await loadI18n(locale);
    return createRouter({
        routeTree,
        context: { locale, i18n },
        rewrite: {
            input: ({ url }) => {
                url.pathname = stripLocale(url.pathname);
                return url;
            },
            output: ({ url }) => {
                url.pathname = localizePath(url.pathname, locale);
                return url;
            },
        },
        defaultPreload: "intent",
        scrollRestoration: true,
        defaultNotFoundComponent: NotFound,
    });
}
