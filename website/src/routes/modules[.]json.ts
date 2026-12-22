import { createFileRoute } from "@tanstack/react-router";

// The list Flow's Modules page reads (docs/architecture/modules.md#community-modules); served by Static Assets, whose
// ETag lets Flow revalidate it.
export const Route = createFileRoute("/modules.json")({
    server: {
        handlers: {
            GET: async () => {
                const { loadCatalog } = await import("@/lib/modules/catalog");
                return Response.json(loadCatalog());
            },
        },
    },
});
