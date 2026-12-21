import { createFileRoute } from "@tanstack/react-router";

import { ModulesPage } from "@/components/modules/modules-page";
import { getCatalog } from "@/lib/modules/get-catalog";
import { pageHead } from "@/lib/seo";
import { modulesMarkdownUrl, modulesUrl } from "@/lib/urls";

export const Route = createFileRoute("/modules")({
    loader: () => getCatalog(),
    staleTime: Number.POSITIVE_INFINITY,
    head: () =>
        pageHead({
            title: "Community Modules",
            description: "社群開發的 Flow 模組：解碼器、來源、影像節點等，每個模組釘住版本與 SHA-256。",
            path: modulesUrl,
            markdown: modulesMarkdownUrl,
        }),
    component: () => <ModulesPage catalog={Route.useLoaderData()} />,
});
