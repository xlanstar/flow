// package-benchmark `BenchmarkMetric`: threshold files use `rawDescription`, History the influx export of
// `description`, which drops spaces. Playback and Size metrics are custom and keep their names.
const builtinDescriptions: Record<string, string> = {
    cpuUser: "Time (user CPU)",
    cpuSystem: "Time (system CPU)",
    cpuTotal: "Time (total CPU)",
    wallClock: "Time (wall clock)",
    throughput: "Throughput (# / s)",
    peakMemoryResident: "Memory (resident peak)",
    peakMemoryResidentDelta: "Memory Δ (resident peak)",
    peakMemoryVirtual: "Memory (virtual peak)",
    mallocCountSmall: "Malloc (small)",
    mallocCountLarge: "Malloc (large)",
    mallocCountTotal: "Malloc (total)",
    freeCountTotal: "Free (total)",
    mallocBytesCount: "Malloc (bytes total)",
    mallocFreeDelta: "Malloc / free Δ",
    allocatedResidentMemory: "Memory (allocated resident)",
    memoryLeaked: "Memory leaked (resident)",
    memoryLeakedBytes: "Malloc / free Δ (bytes)",
    syscalls: "Syscalls (total)",
    contextSwitches: "Context switches",
    threads: "Threads (peak)",
    threadsRunning: "Threads (running)",
    readSyscalls: "Syscalls (read)",
    writeSyscalls: "Syscalls (write)",
    readBytesLogical: "Bytes (read logical)",
    writeBytesLogical: "Bytes (write logical)",
    readBytesPhysical: "Bytes (read physical)",
    writeBytesPhysical: "Bytes (write physical)",
    instructions: "Instructions",
    objectAllocCount: "Object allocs",
    retainCount: "Retains",
    releaseCount: "Releases",
    retainReleaseDelta: "(Alloc + Retain) - Release Δ",
};

/** The History metric name of a threshold key. */
export function historyMetric(key: string): string {
    const description = builtinDescriptions[key];
    return description === undefined ? key : description.replaceAll(" ", "");
}

/** `Thresholds/<target>.<test>.p90.json` → target and test; `undefined` for other files. */
export function parseThresholdFile(file: string): { target: string; test: string } | undefined {
    const match = /^([^.]+)\.(.+)\.p90\.json$/.exec(file);
    if (!match?.[1] || !match[2]) return undefined;
    return { target: match[1], test: match[2] };
}
