import { createFileRoute } from "@tanstack/react-router";
import { createServerFn } from "@tanstack/react-start";
import { staticFunctionMiddleware } from "@tanstack/start-static-server-functions";

import { ModulesPage } from "@/components/modules/modules-page";
import type { CatalogEntry } from "@/lib/modules/catalog";
import { pageHead } from "@/lib/seo";
import { modulesMarkdownUrl, modulesUrl } from "@/lib/urls";

const getModules = createServerFn({ method: "GET" })
    .middleware([staticFunctionMiddleware])
    .handler(async (): Promise<CatalogEntry[]> => {
        const { loadCatalog, sortedModules } = await import("@/lib/modules/catalog");
        return sortedModules(loadCatalog());
    });

export const Route = createFileRoute("/modules")({
    loader: () => getModules(),
    staleTime: Number.POSITIVE_INFINITY,
    head: () =>
        pageHead({
            title: "Community Modules",
            description: "社群開發的 Flow 模組：解碼器、來源、影像節點等，每個模組釘住版本與 SHA-256。",
            path: modulesUrl,
            markdown: modulesMarkdownUrl,
        }),
    component: () => <ModulesPage modules={Route.useLoaderData()} />,
});
