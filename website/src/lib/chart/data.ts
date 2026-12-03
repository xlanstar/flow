// A Markdown table as chart data (DESIGN.md §4.7); parsed at build time, read by the chart components.

/** A numeric cell: `1,215 MiB` → 1215 and `MiB`. */
export interface Cell {
    value: number;
    /** Text after the number; empty for plain numbers. */
    unit: string;
    /** The cell as written. */
    text: string;
}

export interface ChartRow {
    label: string;
    /** One per series; `null` for an empty cell. */
    cells: (Cell | null)[];
}

export interface ChartTable {
    /** The label column, then one column per series. */
    columns: string[];
    rows: ChartRow[];
}

const cellPattern = /^([-+]?\d[\d,]*(?:\.\d+)?)\s*(.*)$/;
const emptyCells = new Set(["", "—", "-"]);

/** `null` for an empty cell (`—`), `undefined` when the text is not a number. */
export function parseCell(text: string): Cell | null | undefined {
    const trimmed = text.trim();
    if (emptyCells.has(trimmed)) return null;
    const match = cellPattern.exec(trimmed);
    if (!match) return undefined;
    return { value: Number(match[1]!.replaceAll(",", "")), unit: match[2]!.trim(), text: trimmed };
}

/** Header and body cells as text → a table; throws on a cell that is not a number. */
export function parseTable(rows: readonly (readonly string[])[]): ChartTable {
    const [header, ...body] = rows;
    if (!header || header.length < 2 || body.length === 0) {
        throw new Error("the table needs a label column, at least one series and one row");
    }
    return {
        columns: header.map((text) => text.trim()),
        rows: body.map((row) => {
            const label = (row[0] ?? "").trim();
            return {
                label,
                cells: header.slice(1).map((column, i) => {
                    const text = row[i + 1] ?? "";
                    const cell = parseCell(text);
                    if (cell === undefined) {
                        throw new Error(`"${label}" × "${column.trim()}": "${text.trim()}" is not a number`);
                    }
                    return cell;
                }),
            };
        }),
    };
}

/** The series names: every column but the label column. */
export function seriesNames(table: ChartTable): string[] {
    return table.columns.slice(1);
}

/** Series indices of `row` in display order: by value when sorted, ties and empty cells in table order, empty cells last. */
export function seriesOrder(row: ChartRow, sort?: "asc" | "desc"): number[] {
    const indices = row.cells.map((_, index) => index);
    if (!sort) return indices;
    const sign = sort === "asc" ? 1 : -1;
    return indices.sort((a, b) => {
        const x = row.cells[a]?.value;
        const y = row.cells[b]?.value;
        if (x === undefined || y === undefined) return (x === undefined ? 1 : 0) - (y === undefined ? 1 : 0);
        return sign * (x - y);
    });
}

const ratioFormat = new Intl.NumberFormat("en-US", { maximumFractionDigits: 1, minimumFractionDigits: 1 });

/** `value` relative to `ref`, e.g. `1.8×`; `undefined` when either is missing or `ref` is 0. */
export function formatRatio(value: number | undefined, ref: number | undefined): string | undefined {
    if (value === undefined || ref === undefined || ref === 0) return undefined;
    return `${ratioFormat.format(value / ref)}×`;
}
