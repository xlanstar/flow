export type Align = "left" | "right";

/** CJK characters take two columns in editors. */
function displayWidth(text: string): number {
    let width = 0;
    for (const char of text)
        width += /[\u1100-\u115f\u2e80-\ua4cf\uac00-\ud7a3\uf900-\ufaff\uff00-\uff60]/u.test(char) ? 2 : 1;
    return width;
}

/** One line per cell; `|` escaped. */
function escapeCell(text: string): string {
    return text.trim().replace(/\s*\n\s*|(?<!\\)\|/g, (s) => (s === "|" ? "\\|" : " "));
}

/**
 * A table padded to line up in editors. `align` defaults to the first column left and the others right, for a label
 * followed by numbers.
 */
export function markdownTable(
    header: readonly string[],
    rows: readonly (readonly string[])[],
    align: readonly Align[] = header.map((_, i) => (i === 0 ? "left" : "right")),
): string {
    const cells = [header, ...rows].map((row) => header.map((_, i) => escapeCell(row[i] ?? "")));
    const widths = header.map((_, i) => Math.max(3, ...cells.map((row) => displayWidth(row[i]!))));
    const pad = (text: string, i: number) => {
        const space = " ".repeat(widths[i]! - displayWidth(text));
        return align[i] === "right" ? space + text : text + space;
    };
    const line = (row: readonly string[]) => `| ${row.map(pad).join(" | ")} |`;
    const rule = `| ${widths.map((w, i) => (align[i] === "right" ? `${"-".repeat(w - 1)}:` : "-".repeat(w))).join(" | ")} |`;
    const [head, ...body] = cells;
    return [line(head!), rule, ...body.map(line)].join("\n");
}
