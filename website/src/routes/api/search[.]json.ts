import { createFileRoute } from "@tanstack/react-router";

export const Route = createFileRoute("/api/search.json")({
    server: {
        handlers: {
            GET: async () => {
                const [{ createFromSource }, { source }] = await Promise.all([
                    import("fumadocs-core/search/server"),
                    import("@/lib/source"),
                ]);
                // Default `multilingual` tokenizer: Chinese and English terms like IOSurface both match.
                // Results rank by score only, so the sort index (about 20% of the file) is left out.
                return createFromSource(source, { sort: { enabled: false } }).staticGET();
            },
        },
    },
});
