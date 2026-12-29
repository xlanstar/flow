// The home page's comparison with the other players: the heaviest clip of the latest `compete --record`.
import { formatRatio } from "../chart/data.ts";
import { competeKeyMetrics, competeKeyValue, summarizeCompete } from "./compete.ts";
import { formatValues } from "./format.ts";
import type { CompeteRun } from "./schema.ts";

/** Metrics a visitor reads without docs/benchmark.md; instructions per frame stays in docs/compete.md. */
const heroMetrics = competeKeyMetrics.filter((key) => key.metrics[0] !== "total.instructionsPerFrame");

export interface CompeteHeroBar {
    player: string;
    flow: boolean;
    reference: boolean;
    value: number;
    text: string;
}

export interface CompeteHeroCard {
    /** The first of a `competeKeyMetrics` entry. */
    metric: string;
    /** The rival's p50 over Flow's, e.g. `4.6×`. */
    ratio: string;
    /** Always IINA, the closest in features. */
    rival: string;
    /** Whether Flow is lower than the rival; every metric here is a cost. */
    better: boolean;
    /** Lowest first. */
    bars: CompeteHeroBar[];
}

export interface CompeteHero {
    clip: string;
    rivals: string[];
    /** Shown for reference only. */
    references: string[];
    cards: CompeteHeroCard[];
}

const rivalId = "iina";

/** `baseline` when recorded, else the first machine; `undefined` without Flow and IINA. */
export function competeHero(
    compete: ReadonlyMap<string, readonly CompeteRun[]>,
    baseline = "m4-max",
): CompeteHero | undefined {
    const runs = compete.get(baseline) ?? compete.values().next().value;
    const summary = runs && summarizeCompete(runs);
    const clip = summary?.clips[0];
    if (!summary || !clip) return undefined;
    const ran = summary.players.filter((p) => p.version !== undefined);
    const cards = heroMetrics.flatMap((key): CompeteHeroCard[] => {
        const players = ran.flatMap((p) => {
            const p50 = competeKeyValue(clip, key, p.id);
            return p50 === undefined ? [] : [{ ...p, p50 }];
        });
        const flow = players.find((p) => p.id === "flow")?.p50;
        const rival = players.find((p) => p.id === rivalId);
        if (flow === undefined || !rival) return [];
        const rivalValue = rival.p50;
        const better = flow <= rivalValue;
        const ratio = better ? formatRatio(rivalValue, flow) : formatRatio(flow, rivalValue);
        if (!ratio) return [];
        const texts = formatValues(
            key.metrics[0]!,
            players.map((p) => p.p50),
        );
        return [
            {
                metric: key.metrics[0]!,
                ratio,
                rival: rival.label,
                better,
                bars: players
                    .map((p, i) => ({
                        player: p.label,
                        flow: p.id === "flow",
                        reference: p.reference,
                        value: p.p50,
                        text: texts[i]!,
                    }))
                    .sort((a, b) => a.value - b.value),
            },
        ];
    });
    if (cards.length === 0) return undefined;
    return {
        clip: clip.label,
        rivals: ran.filter((p) => p.id !== "flow" && !p.reference).map((p) => p.label),
        references: ran.filter((p) => p.reference).map((p) => p.label),
        cards,
    };
}
