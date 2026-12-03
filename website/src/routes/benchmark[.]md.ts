import { createFileRoute } from "@tanstack/react-router";

import { markdownResponse } from "@/lib/http";

export const Route = createFileRoute("/benchmark.md")({
    server: {
        handlers: {
            GET: async () => {
                const [{ loadBenchmark }, { benchmarkMarkdown }] = await Promise.all([
                    import("@/lib/benchmark/load"),
                    import("@/lib/benchmark/summary"),
                ]);
                const { histories, thresholds } = loadBenchmark();
                return markdownResponse(benchmarkMarkdown(histories, thresholds));
            },
        },
    },
});
