// `<!-- chart <type> [key=value…] -->` above a Markdown table (DESIGN.md §4.7).
import * as v from "valibot";

import { type ChartTable, parseTable, seriesNames } from "./data.ts";

/** Bars per row; each series is one bar. */
const BarSpec = v.strictObject({
    type: v.literal("bar"),
    /** `row`: each row has its own scale, for rows of different units. */
    scale: v.optional(v.picklist(["shared", "row"]), "shared"),
    /** The series to emphasize; the others show their ratio to it. */
    ref: v.optional(v.string()),
    /** Bars of each row by value; table order without it. */
    sort: v.optional(v.picklist(["asc", "desc"])),
});

const ChartSpecSchema = v.variant("type", [BarSpec]);

export type ChartSpec = v.InferOutput<typeof ChartSpecSchema>;
export type ChartType = ChartSpec["type"];
export type SpecOf<T extends ChartType> = Extract<ChartSpec, { type: T }>;

export const chartTypes: readonly ChartType[] = ChartSpecSchema.options.map((schema) => schema.entries.type.literal);

/** Checks of a spec against its table; each returns the errors. */
const checks: { [T in ChartType]: (spec: SpecOf<T>, table: ChartTable) => string[] } = {
    bar(spec, table) {
        const errors: string[] = [];
        if (spec.ref !== undefined && !seriesNames(table).includes(spec.ref)) {
            errors.push(`ref "${spec.ref}" is not a column`);
        }
        // Bars of one scale must be comparable.
        const groups = spec.scale === "row" ? table.rows.map((row) => [row]) : [table.rows];
        for (const rows of groups) {
            const units = new Set(rows.flatMap((row) => row.cells.flatMap((cell) => (cell ? [cell.unit] : []))));
            if (units.size > 1) {
                const where = spec.scale === "row" ? `row "${rows[0]!.label}"` : "the table";
                errors.push(`${where} mixes units ${[...units].map((u) => `"${u}"`).join(", ")}; use one unit`);
            }
        }
        return errors;
    },
};

export interface ChartData {
    spec: ChartSpec;
    table: ChartTable;
}

const commentPattern = /^<!--\s*chart(?:\s+([\s\S]*?))?\s*-->$/;
const tokenPattern = /([^\s=]+)(?:=(?:"([^"]*)"|(\S+)))?/g;

/** The words of a chart comment, or `undefined` for other HTML. A bare `key` is `key=true`. */
export function parseChartComment(html: string): { type?: string; options: Record<string, string> } | undefined {
    const match = commentPattern.exec(html.trim());
    if (!match) return undefined;
    let type: string | undefined;
    const options: Record<string, string> = {};
    for (const [, key, quoted, plain] of (match[1] ?? "").matchAll(tokenPattern)) {
        const value = quoted ?? plain;
        if (type === undefined && value === undefined) type = key;
        else options[key!] = value ?? "true";
    }
    return { type, options };
}

/** Validated chart data from a parsed comment and the table's cells as text; throws with every error. */
export function chartData(
    comment: { type?: string; options: Record<string, string> },
    rows: readonly (readonly string[])[],
): ChartData {
    if (!comment.type || !chartTypes.includes(comment.type as ChartType)) {
        throw new Error(`chart type "${comment.type ?? ""}" is not one of ${chartTypes.join(", ")}`);
    }
    const result = v.safeParse(ChartSpecSchema, { ...comment.options, type: comment.type });
    if (!result.success) {
        const issues = result.issues.map((issue) => {
            const key = v.getDotPath(issue);
            return key ? `${key}: ${issue.message}` : issue.message;
        });
        throw new Error(`chart ${comment.type}: ${issues.join("; ")}`);
    }
    const spec = result.output;
    const table = parseTable(rows);
    const check = checks[spec.type] as (spec: ChartSpec, table: ChartTable) => string[];
    const errors = check(spec, table);
    if (errors.length > 0) throw new Error(`chart ${spec.type}: ${errors.join("; ")}`);
    return { spec, table };
}
