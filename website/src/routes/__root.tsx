import { TanStackDevtools } from "@tanstack/react-devtools";
import { createRootRoute, HeadContent, Outlet, Scripts } from "@tanstack/react-router";
import { TanStackRouterDevtoolsPanel } from "@tanstack/react-router-devtools";
import { createServerFn } from "@tanstack/react-start";
import { staticFunctionMiddleware } from "@tanstack/start-static-server-functions";
import type { ReactNode } from "react";

import { Footer } from "@/components/site/footer";
import { Header } from "@/components/site/header";
import { themeScript } from "@/components/site/theme";
import type { NavSection } from "@/lib/nav";
import { tagline } from "@/lib/site";
import { llmsUrl } from "@/lib/urls";

import appCss from "@/styles/app.css?url";

const getNav = createServerFn({ method: "GET" })
    .middleware([staticFunctionMiddleware])
    .handler(async (): Promise<NavSection[]> => (await import("@/lib/source")).docsNav());

export const Route = createRootRoute({
    loader: () => getNav(),
    staleTime: Number.POSITIVE_INFINITY,
    head: () => ({
        meta: [
            { charSet: "utf-8" },
            { name: "viewport", content: "width=device-width, initial-scale=1" },
            { name: "description", content: tagline },
            { name: "theme-color", media: "(prefers-color-scheme: light)", content: "#ffffff" },
            { name: "theme-color", media: "(prefers-color-scheme: dark)", content: "#0b0b0c" },
        ],
        links: [
            { rel: "stylesheet", href: appCss },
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
    return (
        <div className="flex min-h-svh flex-col">
            <a
                href="#main"
                className="bg-background focus:ring-ring sr-only z-50 rounded-md px-3 py-2 focus:not-sr-only focus:fixed focus:top-2 focus:left-2 focus:ring-2"
            >
                跳到主要內容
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
    return (
        <html lang="zh-Hant-TW" suppressHydrationWarning>
            <head>
                <HeadContent />
            </head>
            <body>
                {children}
                <TanStackDevtools plugins={[{ name: "TanStack Router", render: <TanStackRouterDevtoolsPanel /> }]} />
                <Scripts />
            </body>
        </html>
    );
}
