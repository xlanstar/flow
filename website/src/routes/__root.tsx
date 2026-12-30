import type { I18n } from "@lingui/core";
import { I18nProvider } from "@lingui/react";
import { Trans } from "@lingui/react/macro";
import { TanStackDevtools } from "@tanstack/react-devtools";
import {
    createRootRouteWithContext,
    HeadContent,
    Outlet,
    Scripts,
    useHydrated,
    useRouterState,
} from "@tanstack/react-router";
import { TanStackRouterDevtoolsPanel } from "@tanstack/react-router-devtools";
import { createServerFn } from "@tanstack/react-start";
import { staticFunctionMiddleware } from "@tanstack/start-static-server-functions";
import type { ReactNode } from "react";

import { Footer } from "@/components/site/footer";
import { Header } from "@/components/site/header";
import { themeScript } from "@/components/site/theme";
import { localeChunk } from "@/lib/i18n";
import { htmlLang, type Locale } from "@/lib/locale";
import type { NavSection } from "@/lib/nav";
import { taglines } from "@/lib/site";
import { llmsUrl } from "@/lib/urls";

import appCss from "@/styles/app.css?url";

const getNav = createServerFn({ method: "GET" })
    .middleware([staticFunctionMiddleware])
    .handler(async (): Promise<NavSection[]> => (await import("@/lib/source")).docsNav());

interface RouterContext {
    locale: Locale;
    i18n: I18n;
}

export const Route = createRootRouteWithContext<RouterContext>()({
    loader: () => getNav(),
    staleTime: Number.POSITIVE_INFINITY,
    head: ({ match }) => ({
        meta: [
            { charSet: "utf-8" },
            { name: "viewport", content: "width=device-width, initial-scale=1" },
            { name: "description", content: taglines[match.context.locale] },
            { name: "theme-color", media: "(prefers-color-scheme: light)", content: "#ffffff" },
            { name: "theme-color", media: "(prefers-color-scheme: dark)", content: "#0b0b0c" },
        ],
        links: [
            { rel: "stylesheet", href: appCss },
            // Hydration waits for the messages; without this they load only after the entry runs.
            ...[localeChunk(match.context.locale)].flatMap((href) => (href ? [{ rel: "modulepreload", href }] : [])),
            { rel: "icon", href: "/favicon.svg", type: "image/svg+xml" },
            { rel: "apple-touch-icon", href: "/apple-touch-icon.png" },
            { rel: "alternate", type: "text/plain", href: llmsUrl, title: "llms.txt" },
        ],
        scripts: [{ children: themeScript }],
    }),
    component: RootComponent,
    shellComponent: RootDocument,
});

function RootComponent() {
    const nav = Route.useLoaderData();
    const hydrated = useHydrated();
    // Only this route matches a missing page. Its HTML is that of /404, whose link states hydration would keep, so the
    // key mounts the page anew after it.
    const missing = useRouterState({ select: (state) => state.matches.length === 1 });
    return (
        <div key={missing && !hydrated ? "404.html" : "page"} className="flex min-h-svh flex-col">
            <a
                href="#main"
                className="bg-background focus:ring-ring sr-only z-50 rounded-md px-3 py-2 focus:not-sr-only focus:fixed focus:top-2 focus:left-2 focus:ring-2"
            >
                <Trans>Skip to content</Trans>
            </a>
            <Header nav={nav} />
            <div id="main" className="flex flex-1 flex-col">
                <Outlet />
            </div>
            <Footer />
        </div>
    );
}

function RootDocument({ children }: { children: ReactNode }) {
    const { locale, i18n } = Route.useRouteContext();
    return (
        <html lang={htmlLang[locale]} suppressHydrationWarning>
            <head>
                <HeadContent />
            </head>
            <body>
                <I18nProvider i18n={i18n}>{children}</I18nProvider>
                <TanStackDevtools plugins={[{ name: "TanStack Router", render: <TanStackRouterDevtoolsPanel /> }]} />
                <Scripts />
            </body>
        </html>
    );
}
