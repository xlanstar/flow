// The Size target as a report: what the app is made of, what changed, and every metric in a table.
import type { Series, SeriesRun } from "./series";

const totalMetric = "totalBytes";

/** Short name without the metric's prefix and unit suffix; other metrics, such as `linkMap.symbolBytes`, stay whole. */
export function sizeName(metric: string): string {
    if (!/^(executable|frameworks|modules|metallibs|resources)\./.test(metric)) return metric;
    return metric
        .replace(/^(executable|frameworks|modules|resources)\./, "")
        .replace(/^metallibs\.(?:.*\/)?/, "")
        .replace(/\.(bytes|symbolBytes)$/, "");
}

export type ModuleGroup = "flow" | "c" | "system";

export const moduleGroupLabels: Record<ModuleGroup, string> = {
    flow: "Flow 模組",
    c: "FFmpeg 與 C 函式庫",
    system: "系統與 Swift runtime",
};

/** Owner of a `modules.*` metric. */
export function moduleGroup(metric: string): ModuleGroup {
    const name = sizeName(metric);
    if (name.startsWith("Flow")) return "flow";
    // `libsw` alone would take `libswiftCore`.
    if (/^lib(av|swresample|swscale|postproc|dav1d|ass)/.test(name)) return "c";
    return "system";
}

const minShare = 0.01;

export interface Segment {
    metric: string;
    label: string;
    value: number;
    /** What the rest holds: the items under `minShare`, then the bytes no metric names. */
    parts?: Segment[];
}

/**
 * The bundle split into the executable, each framework, metallib and resource, and the rest; `undefined` without a
 * total. `resources.*` leave out metallibs, so nothing counts twice; History before them has the resources in the rest.
 * Items under `minShare` of the total go into the rest.
 */
export function composition(latest: ReadonlyMap<string, number>): { total: number; segments: Segment[] } | undefined {
    const total = latest.get(totalMetric);
    if (total === undefined) return undefined;
    const segments: Segment[] = [];
    const executable = latest.get("executable.sliceBytes");
    if (executable !== undefined)
        segments.push({ metric: "executable.sliceBytes", label: "主執行檔", value: executable });
    for (const [metric, value] of latest) {
        if (/^(frameworks|metallibs|resources)\./.test(metric))
            segments.push({ metric, label: sizeName(metric), value });
    }
    segments.sort((a, b) => b.value - a.value);
    const shown = segments.filter((s) => s.value >= total * minShare);
    const parts = segments.filter((s) => s.value < total * minShare);
    const unnamed = total - segments.reduce((sum, s) => sum + s.value, 0);
    if (unnamed > 0) parts.push({ metric: totalMetric, label: "未分項", value: unnamed });
    const rest = parts.reduce((sum, s) => sum + s.value, 0);
    if (rest > 0) shown.push({ metric: totalMetric, label: "其他檔案", value: rest, parts });
    return { total, segments: shown };
}

/** Where the bytes went; segments and `linkMap.symbolBytes` are sums of these and would repeat them. */
const attributed = /^(modules|frameworks|metallibs|resources)\.|^executable\.(dylibCount|extraDylibCount)$/;

export interface SizeChange {
    metric: string;
    delta: number;
}

export interface SizeEvent {
    run: SeriesRun;
    /** Change of `totalBytes`, 0 when it is unchanged or missing. */
    total: number;
    /** Changed modules, frameworks, metallibs, resources and dylib counts, largest change first. */
    changes: SizeChange[];
}

/** Runs that changed any metric from the shown run before, latest first; Size is deterministic, so any change counts. */
export function sizeEvents(
    series: readonly Series[],
    runs: readonly SeriesRun[],
    shown: readonly number[],
    limit: number,
): SizeEvent[] {
    const events: SizeEvent[] = [];
    for (let i = shown.length - 1; i > 0 && events.length < limit; i--) {
        const [before, after] = [shown[i - 1]!, shown[i]!];
        let total = 0;
        const changes: SizeChange[] = [];
        for (const s of series) {
            const [from, to] = [s.p50[before], s.p50[after]];
            if (from == null || to == null || from === to) continue;
            if (s.metric === totalMetric) total = to - from;
            else if (attributed.test(s.metric)) changes.push({ metric: s.metric, delta: to - from });
        }
        if (total === 0 && changes.length === 0) continue;
        changes.sort((a, b) => Math.abs(b.delta) - Math.abs(a.delta));
        events.push({ run: runs[after]!, total, changes });
    }
    return events;
}
