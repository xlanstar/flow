import { createFileRoute } from "@tanstack/react-router";

import { markdownResponse } from "@/lib/http";

export const Route = createFileRoute("/benchmark.md")({
    server: {
        handlers: {
            GET: async () => {
                const [{ loadBenchmark }, { benchmarkMarkdown }, { loadI18n }] = await Promise.all([
                    import("@/lib/benchmark/load"),
                    import("@/lib/benchmark/summary"),
                    import("@/lib/i18n"),
                ]);
                const { histories, thresholds } = loadBenchmark();
                return markdownResponse(benchmarkMarkdown(histories, thresholds, await loadI18n("en")));
            },
        },
    },
});
