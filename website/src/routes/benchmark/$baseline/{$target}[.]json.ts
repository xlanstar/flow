import { createFileRoute } from "@tanstack/react-router";

export const Route = createFileRoute("/benchmark/$baseline/{$target}.json")({
    server: {
        handlers: {
            GET: async ({ params }) => {
                const [{ loadBenchmark }, { buildSeriesFile }] = await Promise.all([
                    import("@/lib/benchmark/load"),
                    import("@/lib/benchmark/series"),
                ]);
                const { histories, thresholds } = loadBenchmark();
                const runs = histories.get(params.baseline);
                if (!runs) return new Response("Not found\n", { status: 404 });
                return Response.json(buildSeriesFile(runs, params.target, thresholds));
            },
        },
    },
});
