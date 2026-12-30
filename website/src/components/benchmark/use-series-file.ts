import { QueryClient, useQuery } from "@tanstack/react-query";
import { useHydrated } from "@tanstack/react-router";

import type { SeriesFile } from "@/lib/benchmark/series";
import { seriesUrl } from "@/lib/urls";

// Series files never change within a build. useQuery never fetches during SSR, so one shared client holds browser data only.
const client = new QueryClient({ defaultOptions: { queries: { staleTime: Number.POSITIVE_INFINITY, retry: false } } });

/** `seriesUrl(baseline, target)`, downloaded when selected. */
export function useSeriesFile(baseline: string, target: string): { data?: SeriesFile; error?: Error } {
    const url = seriesUrl(baseline, target);
    const { data, error } = useQuery(
        {
            // Until then the target is the default one, not the URL's (useBenchmarkSearch).
            enabled: useHydrated(),
            queryKey: ["series", url],
            queryFn: async ({ signal }) => {
                const response = await fetch(url, { signal });
                if (!response.ok) throw new Error(`${response.status} ${url}`);
                return (await response.json()) as SeriesFile;
            },
        },
        client,
    );
    return { data, error: error ?? undefined };
}
