import { createFileRoute, stripSearchParams } from "@tanstack/react-router";
import * as v from "valibot";

import { BenchmarkPage } from "@/components/benchmark/benchmark-page";
import { getSummary } from "@/lib/benchmark/get-summary";
import { targets } from "@/lib/benchmark/schema";
import { pageHead } from "@/lib/seo";
import { benchmarkMarkdownUrl, benchmarkUrl } from "@/lib/urls";

const defaults = { target: "Playback", q: "", constant: false, dirty: true } as const;

const searchSchema = v.object({
    baseline: v.optional(v.string()),
    target: v.optional(v.fallback(v.picklist(targets), defaults.target), defaults.target),
    q: v.optional(v.fallback(v.string(), defaults.q), defaults.q),
    /** Show series whose values never change. */
    constant: v.optional(v.fallback(v.boolean(), defaults.constant), defaults.constant),
    /** Show runs from a dirty working tree. */
    dirty: v.optional(v.fallback(v.boolean(), defaults.dirty), defaults.dirty),
});

export const Route = createFileRoute("/benchmark/")({
    validateSearch: searchSchema,
    // Defaults stay out of the URL.
    search: { middlewares: [stripSearchParams(defaults)] },
    loader: () => getSummary(),
    staleTime: Number.POSITIVE_INFINITY,
    head: () =>
        pageHead({
            title: "Benchmark",
            description: "Flow 在各機器的 benchmark 歷史趨勢：CPU、記憶體、首幀時間與 binary size。",
            path: benchmarkUrl,
            markdown: benchmarkMarkdownUrl,
        }),
    component: () => <BenchmarkPage machines={Route.useLoaderData()} />,
});
