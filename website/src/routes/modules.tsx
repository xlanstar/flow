import { msg } from "@lingui/core/macro";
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
    head: ({ match: { context } }) =>
        pageHead({
            locale: context.locale,
            title: "Community Modules",
            description: context.i18n._(
                msg`Flow modules by the community: decoders, sources, image processing nodes, and more, each pinned to a version and its SHA-256.`,
            ),
            path: modulesUrl,
            markdown: modulesMarkdownUrl,
        }),
    component: () => <ModulesPage modules={Route.useLoaderData()} />,
});
