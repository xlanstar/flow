// Grouped by name so new metrics need no list; unmatched ones go to 其他.

export interface Category {
    id: string;
    label: string;
    match: RegExp;
}

/** Display order on /benchmark; patterns are disjoint. */
export const categories: readonly Category[] = [
    { id: "startup", label: "啟動", match: /^startup\./ },
    { id: "seek", label: "Seek", match: /^seek\./ },
    { id: "reselect", label: "模組改選", match: /^reselect\./ },
    { id: "cpu", label: "CPU", match: /^(totalCPU|cpuPercent|cyclesPer|instructionsPer|engineThreadsCPU)/ },
    { id: "memory", label: "記憶體", match: /Footprint|^metalAllocated|^engineThreadsMallocs/ },
    {
        id: "frames",
        label: "影格",
        match: /^(frames|fps|vsyncs|presentJitter|cadenceBreaks|passCount|surfaceMismatches)/,
    },
    { id: "gpu", label: "GPU", match: /^gpuTime/ },
    { id: "power", label: "電力與喚醒", match: /Milliwatts|Wakeups/ },
    { id: "executable", label: "執行檔", match: /^(executable\.|linkMap\.|totalBytes$)/ },
    { id: "modules", label: "模組符號", match: /^modules\./ },
    { id: "bundled", label: "Framework 與資源", match: /^(frameworks|metallibs|resources)\./ },
    { id: "threads", label: "執行緒與行程", match: /^(threads|processes)\./ },
    { id: "counters", label: "計數器", match: /^counters\./ },
    // package-benchmark built-ins are capitalized (`Time(wallclock)`, `Instructions`); Flow's own metrics are camelCase.
    { id: "builtin", label: "package-benchmark", match: /^[A-Z]/ },
    { id: "environment", label: "量測狀態", match: /^environment\./ },
];

const other: Category = { id: "other", label: "其他", match: /$^/ };

export function categoryOf(metric: string): Category {
    return categories.find((c) => c.match.test(metric)) ?? other;
}

/** Groups items by category in display order, skipping empty categories. */
export function groupByCategory<T>(items: readonly T[], metric: (item: T) => string): [Category, T[]][] {
    const out = new Map<Category, T[]>([...categories, other].map((c) => [c, []]));
    for (const item of items) out.get(categoryOf(metric(item)))!.push(item);
    return [...out].filter(([, list]) => list.length > 0);
}
