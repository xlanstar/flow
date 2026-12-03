import { cn } from "cn";

import { type Cell, type ChartTable, formatRatio, seriesNames, seriesOrder } from "@/lib/chart/data";
import type { SpecOf } from "@/lib/chart/spec";

const maxOf = (cells: readonly (Cell | null)[]) => Math.max(0, ...cells.map((cell) => cell?.value ?? 0));

/** One group per row, one bar per series; values stay as written, so the bars need no axis. */
export function BarChart({ spec, table }: { spec: SpecOf<"bar">; table: ChartTable }) {
    const names = seriesNames(table);
    const refIndex = spec.ref === undefined ? -1 : names.indexOf(spec.ref);
    const tableMax = maxOf(table.rows.flatMap((row) => row.cells));
    return (
        <div className={cn("grid gap-x-8 gap-y-5", spec.scale === "row" && table.rows.length > 1 && "sm:grid-cols-2")}>
            {table.rows.map((row) => {
                const max = spec.scale === "row" ? maxOf(row.cells) : tableMax;
                const ref = row.cells[refIndex]?.value;
                return (
                    <div key={row.label} className="flex flex-col gap-1.5">
                        <div className="text-sm font-medium">{row.label}</div>
                        <ul
                            aria-label={row.label}
                            className={cn(
                                // Inside .prose: no list style or margins.
                                "my-0 grid list-none items-center gap-x-2 gap-y-1 ps-0 text-xs",
                                refIndex === -1
                                    ? "grid-cols-[auto_minmax(0,1fr)_auto]"
                                    : "grid-cols-[auto_minmax(0,1fr)_auto_auto]",
                            )}
                        >
                            {seriesOrder(row, spec.sort).map((index) => {
                                const name = names[index]!;
                                const cell = row.cells[index] ?? null;
                                const emphasized = index === refIndex;
                                const ratio = refIndex === -1 || emphasized ? undefined : formatRatio(cell?.value, ref);
                                return (
                                    <li key={name} className="col-span-full my-0 grid grid-cols-subgrid items-center">
                                        <span className={cn(emphasized ? "font-medium" : "text-muted-foreground")}>
                                            {name}
                                        </span>
                                        <span aria-hidden="true" className="bg-muted h-2 overflow-hidden rounded-full">
                                            <span
                                                className={cn(
                                                    "block h-full rounded-full",
                                                    refIndex === -1
                                                        ? "bg-foreground/60"
                                                        : emphasized
                                                          ? "bg-signal"
                                                          : "bg-muted-foreground/45",
                                                )}
                                                style={{ width: max > 0 ? `${((cell?.value ?? 0) / max) * 100}%` : 0 }}
                                            />
                                        </span>
                                        <span className="text-end tabular-nums">{cell?.text ?? "—"}</span>
                                        {refIndex !== -1 && (
                                            <span className="text-muted-foreground min-w-8 text-end tabular-nums">
                                                {ratio}
                                            </span>
                                        )}
                                    </li>
                                );
                            })}
                        </ul>
                    </div>
                );
            })}
        </div>
    );
}
