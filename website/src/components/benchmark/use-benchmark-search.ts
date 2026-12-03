import { getRouteApi } from "@tanstack/react-router";

const route = getRouteApi("/benchmark/");

/** The search params of `/benchmark` and a setter that merges a patch into them without a history entry. */
export function useBenchmarkSearch() {
    const search = route.useSearch();
    const navigate = route.useNavigate();
    const update = (patch: Partial<typeof search>) =>
        void navigate({ search: (prev) => ({ ...prev, ...patch }), replace: true, resetScroll: false });
    return [search, update] as const;
}
