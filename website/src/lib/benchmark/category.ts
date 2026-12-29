// Grouped by name so new metrics need no list; unmatched ones go to Other.
import type { MessageDescriptor } from "@lingui/core";
import { msg } from "@lingui/core/macro";

export interface Category {
    id: string;
    label: MessageDescriptor;
    match: RegExp;
}

/** Display order on /benchmark; patterns are disjoint. */
export const categories: readonly Category[] = [
    { id: "startup", label: msg`Startup`, match: /^startup\./ },
    { id: "seek", label: msg`Seeking`, match: /^seek\./ },
    { id: "reselect", label: msg`Module reselection`, match: /^reselect\./ },
    { id: "cpu", label: msg`CPU`, match: /^(totalCPU|cpuPercent|cyclesPer|instructionsPer|engineThreadsCPU)/ },
    { id: "memory", label: msg`Memory`, match: /Footprint|^metalAllocated|^engineThreadsMallocs/ },
    {
        id: "frames",
        label: msg`Frames`,
        match: /^(frames|fps|vsyncs|presentJitter|cadenceBreaks|passCount|surfaceMismatches)/,
    },
    { id: "gpu", label: msg`GPU`, match: /^gpuTime/ },
    { id: "power", label: msg`Power and wakeups`, match: /Milliwatts|Wakeups/ },
    { id: "executable", label: msg`Executable`, match: /^(executable\.|linkMap\.|totalBytes$)/ },
    { id: "modules", label: msg`Module symbols`, match: /^modules\./ },
    { id: "bundled", label: msg`Frameworks and resources`, match: /^(frameworks|metallibs|resources)\./ },
    { id: "threads", label: msg`Threads and processes`, match: /^(threads|processes)\./ },
    { id: "counters", label: msg`Counters`, match: /^counters\./ },
    // package-benchmark built-ins are capitalized (`Time(wallclock)`, `Instructions`); Flow's own metrics are camelCase.
    { id: "builtin", label: msg`package-benchmark`, match: /^[A-Z]/ },
    { id: "environment", label: msg`Measurement conditions`, match: /^environment\./ },
];

const other: Category = { id: "other", label: msg`Other`, match: /$^/ };

export function categoryOf(metric: string): Category {
    return categories.find((c) => c.match.test(metric)) ?? other;
}

/** Groups items by category in display order, skipping empty categories. */
export function groupByCategory<T>(items: readonly T[], metric: (item: T) => string): [Category, T[]][] {
    const out = new Map<Category, T[]>([...categories, other].map((c) => [c, []]));
    for (const item of items) out.get(categoryOf(metric(item)))!.push(item);
    return [...out].filter(([, list]) => list.length > 0);
}
