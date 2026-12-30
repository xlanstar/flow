import { getRouteApi, useHydrated } from "@tanstack/react-router";

import { searchDefaults } from "@/lib/benchmark/search";

const route = getRouteApi("/benchmark/");

/**
 * The search params of `/benchmark` and a setter that merges a patch into them without a history entry. The page is
 * prerendered with the defaults, so hydration gets those too: it keeps the attributes of the HTML.
 */
export function useBenchmarkSearch() {
    const current = route.useSearch();
    const search: typeof current = useHydrated() ? current : searchDefaults;
    const navigate = route.useNavigate();
    const update = (patch: Partial<typeof search>) =>
        void navigate({ search: (prev) => ({ ...prev, ...patch }), replace: true, resetScroll: false });
    return [search, update] as const;
}
