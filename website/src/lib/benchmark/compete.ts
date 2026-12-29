// `scripts/bench.sh compete --record` (docs/benchmark.md#comparison-with-other-players): the latest record, by clip, metric and player.
// Rendered into docs/compete.md by compete-doc.ts.
import type { CompeteRun } from "./schema";

export interface CompetePlayer {
    /** Scenario name prefix. */
    id: string;
    label: string;
    /** `undefined` when the player did not run (not installed); empty when its version is unknown. */
    version?: string;
    /** Far fewer features (no MKV, subtitles or shaders), so shown for reference only. */
    reference: boolean;
}

/** Display order; players found only in a record follow with their id as the label. */
const knownPlayers: readonly { id: string; label: string; reference?: boolean }[] = [
    { id: "flow", label: "Flow" },
    { id: "iina", label: "IINA" },
    { id: "mpv", label: "mpv" },
    { id: "vlc", label: "VLC" },
    { id: "quicktime-player", label: "QuickTime Player", reference: true },
];

const clipLabels: Record<string, string> = {
    "4k-hevc10-60p": "4K HEVC 10-bit HDR10 60p",
    "1080p-h264-24p": "1080p H.264 23.976p",
    "1080p-h264-30p": "1080p H.264 30p",
};

export interface CompeteKeyMetric {
    /** Summed by p50; the first names the unit. */
    metrics: readonly string[];
    /** In docs/compete.md; the home page translates it by the first metric. */
    label: string;
}

/**
 * Charted in docs/compete.md, in the reading order of docs/benchmark.md#comparison-with-other-players: workload and energy first, then rates
 * that vary with scheduling. GPU adds `WindowServer` (docs/benchmark.md#comparison-with-other-players).
 */
export const competeKeyMetrics: readonly CompeteKeyMetric[] = [
    { metrics: ["total.instructionsPerFrame"], label: "Instructions per frame" },
    { metrics: ["total.powerMilliwatts"], label: "CPU power" },
    { metrics: ["total.cpuPercentX100"], label: "CPU" },
    {
        metrics: ["total.gpuPercentX100", "windowServer.gpuPercentX100"],
        label: "GPU (including WindowServer)",
    },
    { metrics: ["player.physFootprintBytes"], label: "Memory" },
];

/** The p50 of `key` for `player` in `clip`; `undefined` unless every metric has the player. */
export function competeKeyValue(clip: CompeteClip, key: CompeteKeyMetric, player: string): number | undefined {
    let sum = 0;
    for (const name of key.metrics) {
        const p50 = clip.metrics.find((m) => m.metric === name)?.values[player]?.p50;
        if (p50 === undefined) return undefined;
        sum += p50;
    }
    return sum;
}

const groupOrder = ["total", "player", "decoder", "windowServer", "gpu", "environment"];

export interface CompeteValue {
    p25: number;
    p50: number;
    p75: number;
    samples: number;
}

export interface CompeteMetric {
    metric: string;
    /** By player id; absent when the player did not run. */
    values: Record<string, CompeteValue>;
}

export interface CompeteClip {
    clip: string;
    label: string;
    metrics: CompeteMetric[];
}

export interface CompeteSummary {
    date: string;
    commit: string;
    dirty: boolean;
    macOS: string;
    display: string;
    players: CompetePlayer[];
    clips: CompeteClip[];
}

/** `flow-4k-hevc10-60p` → `flow`, `4k-hevc10-60p`. Known ids may contain `-`; other ids end at the first `-`. */
export function splitCompeteTest(test: string): { player: string; clip: string } | undefined {
    const known = knownPlayers.find((p) => test.startsWith(`${p.id}-`))?.id;
    const index = known ? known.length : test.indexOf("-");
    if (index <= 0 || index === test.length - 1) return undefined;
    return { player: test.slice(0, index), clip: test.slice(index + 1) };
}

function metricOrder(metric: string): [number, string] {
    const group = groupOrder.indexOf(metric.split(".")[0]!);
    return [group === -1 ? groupOrder.length : group, metric];
}

/** The latest record of `runs`; `undefined` without records. */
export function summarizeCompete(runs: readonly CompeteRun[]): CompeteSummary | undefined {
    const run = runs.at(-1);
    if (!run) return undefined;
    const clips = new Map<string, Map<string, CompeteMetric>>();
    const seen = new Set<string>();
    for (const result of run.results) {
        const parts = splitCompeteTest(result.test);
        if (!parts) continue;
        seen.add(parts.player);
        let metrics = clips.get(parts.clip);
        if (!metrics) clips.set(parts.clip, (metrics = new Map()));
        let metric = metrics.get(result.metric);
        if (!metric) metrics.set(result.metric, (metric = { metric: result.metric, values: {} }));
        const { p25, p50, p75, samples } = result;
        metric.values[parts.player] = { p25, p50, p75, samples };
    }
    const ids = [
        ...knownPlayers.map((p) => p.id),
        ...[...seen, ...Object.keys(run.players)].filter((id) => !knownPlayers.some((p) => p.id === id)).sort(),
    ];
    return {
        date: run.date,
        commit: run.commit,
        dirty: run.dirty,
        macOS: run.macOS,
        display: run.display,
        players: [...new Set(ids)].map((id) => {
            const known = knownPlayers.find((p) => p.id === id);
            return {
                id,
                label: known?.label ?? id,
                version: seen.has(id) ? (run.players[id] ?? "") : undefined,
                reference: known?.reference ?? false,
            };
        }),
        clips: [...clips]
            .map(([clip, metrics]) => ({
                clip,
                label: clipLabels[clip] ?? clip,
                metrics: [...metrics.values()].sort((a, b) => {
                    const [ga, ma] = metricOrder(a.metric);
                    const [gb, mb] = metricOrder(b.metric);
                    return ga - gb || ma.localeCompare(mb);
                }),
            }))
            // Known clips in their listed order, heaviest first.
            .sort((a, b) => clipRank(a.clip) - clipRank(b.clip) || a.clip.localeCompare(b.clip)),
    };
}

function clipRank(clip: string): number {
    const index = Object.keys(clipLabels).indexOf(clip);
    return index === -1 ? Number.MAX_SAFE_INTEGER : index;
}
