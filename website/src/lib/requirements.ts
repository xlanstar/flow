export interface Requirement {
    /** `PLAY-01`; empty when the item has no id. */
    id: string;
    /** The rest of the line without the unplanned marker, Markdown inline code kept as backticks. */
    text: string;
    done: boolean;
    /** Marked `— unplanned`: roadmap/ has no plan or design for it yet. */
    unplanned: boolean;
}

const unplannedMarker = /\s+—\s+unplanned$/;

export interface RequirementGroup {
    code: string;
    name: string;
    /** The heading text, for its anchor in docs/requirements.md. */
    heading: string;
    done: number;
    total: number;
    items: Requirement[];
}

/** Task list items under each `## <CODE> <name>` of docs/requirements.md. */
export function parseRequirements(markdown: string): RequirementGroup[] {
    const groups: RequirementGroup[] = [];
    for (const line of markdown.split("\n")) {
        const heading = /^##\s+((\S+)\s+(.+?))\s*$/.exec(line);
        if (heading) {
            groups.push({ code: heading[2]!, name: heading[3]!, heading: heading[1]!, done: 0, total: 0, items: [] });
            continue;
        }
        const task = /^\s*[-*]\s+\[([ xX])\]\s+(?:([A-Z]+-\d+)\s+)?(.*?)\s*$/.exec(line);
        const group = groups.at(-1);
        if (task && group) {
            const done = task[1] !== " ";
            const text = task[3]!;
            const unplanned = unplannedMarker.test(text);
            group.items.push({ id: task[2] ?? "", text: text.replace(unplannedMarker, ""), done, unplanned });
            group.total++;
            if (done) group.done++;
        }
    }
    return groups.filter((group) => group.total > 0);
}
