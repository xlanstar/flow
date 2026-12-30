import { msg } from "@lingui/core/macro";
import { createFileRoute, stripSearchParams } from "@tanstack/react-router";

import { BenchmarkPage } from "@/components/benchmark/benchmark-page";
import { getSummary } from "@/lib/benchmark/get-summary";
import { searchDefaults, searchSchema } from "@/lib/benchmark/search";
import { pageHead } from "@/lib/seo";
import { benchmarkMarkdownUrl, benchmarkUrl } from "@/lib/urls";

export const Route = createFileRoute("/benchmark/")({
    validateSearch: searchSchema,
    // Defaults stay out of the URL.
    search: { middlewares: [stripSearchParams(searchDefaults)] },
    loader: () => getSummary(),
    staleTime: Number.POSITIVE_INFINITY,
    head: ({ match: { context } }) =>
        pageHead({
            locale: context.locale,
            title: "Benchmark",
            description: context.i18n._(
                msg`Flow's benchmark history on each machine: CPU, memory, time to first frame, and binary size.`,
            ),
            path: benchmarkUrl,
            markdown: benchmarkMarkdownUrl,
        }),
    component: () => <BenchmarkPage machines={Route.useLoaderData()} />,
});
