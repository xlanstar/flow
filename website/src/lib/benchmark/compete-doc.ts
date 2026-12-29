// Build time only: the generated part of docs/compete.md, from History/Compete/ (`bun run compete-doc`).
import path from "node:path";

import { isoDate } from "../date.ts";
import { markdownTable } from "../markdown-table.ts";
import { repoRoot } from "../project.ts";
import { repoUrl } from "../site.ts";
import { competeKeyMetrics, competeKeyValue, summarizeCompete } from "./compete.ts";
import { formatValues } from "./format.ts";
import type { CompeteRun } from "./schema.ts";

export const competeDocPath = path.join(repoRoot, "docs", "compete.md");

const startMarker = "<!-- compete:start -->";
const endMarker = "<!-- compete:end -->";

/** The latest record of each machine: environment, then a bar chart of the key metrics per clip. */
export function competeSection(compete: ReadonlyMap<string, readonly CompeteRun[]>): string {
    const out: string[] = [];
    for (const [baseline, runs] of compete) {
        const run = runs.at(-1);
        const summary = summarizeCompete(runs);
        if (!run || !summary) continue;
        const ran = summary.players.filter((p) => p.version !== undefined);
        const versions = summary.players.map((p) =>
            p.version === undefined ? `${p.label} not installed` : `${p.label} ${p.version || "(unknown version)"}`,
        );
        out.push(
            `## ${baseline}`,
            "",
            `- ${run.chip} (${run.model}), macOS ${run.macOS}`,
            `- ${versions.join(", ")}`,
            `- Display: ${run.display}`,
            `- ${isoDate.format(new Date(run.date))}, commit [\`${run.commit.slice(0, 7)}\`](${repoUrl}/commit/${run.commit})${run.dirty ? " (dirty)" : ""}, [raw records](../Benchmarks/History/Compete/${baseline}.jsonl)`,
            "",
        );
        const ref = ran.find((p) => p.id === "flow");
        for (const clip of summary.clips) {
            const rows = competeKeyMetrics.flatMap((key) => {
                const values = ran.map((p) => competeKeyValue(clip, key, p.id));
                return values.some((value) => value !== undefined)
                    ? [[key.label, ...formatValues(key.metrics[0]!, values)]]
                    : [];
            });
            if (rows.length === 0) continue;
            out.push(
                `### ${clip.label}`,
                "",
                `<!-- chart bar scale=row sort=asc${ref ? ` ref=${ref.label}` : ""} -->`,
                "",
                markdownTable(["Metric", ...ran.map((p) => (p.reference ? `${p.label} (reference)` : p.label))], rows),
                "",
            );
        }
    }
    return out.length > 0 ? out.join("\n").trimEnd() : "No records.";
}

/** `doc` with `section` between its markers. */
export function replaceCompeteSection(doc: string, section: string): string {
    const start = doc.indexOf(startMarker);
    const end = doc.indexOf(endMarker);
    if (start === -1 || end < start) throw new Error(`docs/compete.md needs ${startMarker} and ${endMarker}`);
    return `${doc.slice(0, start + startMarker.length)}\n\n${section}\n\n${doc.slice(end)}`;
}
