import { cn } from "cn";
import { ArrowDownIcon, ArrowUpIcon } from "lucide-react";
import type { ReactNode } from "react";

import { TableHead } from "@/components/ui/table";

export type SortDirection = "ascending" | "descending";

/** `null` keeps the rows in their natural order. */
export type Sort<K> = { key: K; direction: SortDirection } | null;

const flip = (direction: SortDirection): SortDirection => (direction === "ascending" ? "descending" : "ascending");

/** Each click on a column steps through `first`, the opposite direction, then no sort. */
export function nextSort<K>(current: Sort<K>, key: K, first: SortDirection): Sort<K> {
    if (current?.key !== key) return { key, direction: first };
    return current.direction === first ? { key, direction: flip(first) } : null;
}

/** Orders by `direction`, with missing values last either way. */
export function compareBy(a: number | undefined, b: number | undefined, direction: SortDirection): number {
    if (a === undefined || b === undefined) return a === b ? 0 : a === undefined ? 1 : -1;
    return direction === "ascending" ? a - b : b - a;
}

export function SortableHead<K>({
    sort,
    sortKey,
    first = "descending",
    onSort,
    className,
    children,
}: {
    sort: Sort<K>;
    sortKey: K;
    /** Text sorts ascending first, numbers largest first. */
    first?: SortDirection;
    onSort: (sort: Sort<K>) => void;
    className?: string;
    children: ReactNode;
}) {
    const direction = sort?.key === sortKey ? sort.direction : undefined;
    const Icon = direction === "ascending" ? ArrowUpIcon : ArrowDownIcon;
    return (
        <TableHead aria-sort={direction} className={className}>
            <button
                type="button"
                onClick={() => onSort(nextSort(sort, sortKey, first))}
                className={cn(
                    "hover:text-foreground inline-flex items-center gap-1 rounded-sm transition-colors",
                    direction && "text-foreground",
                )}
            >
                {children}
                <Icon aria-hidden="true" className={cn("size-3 shrink-0", !direction && "invisible")} />
            </button>
        </TableHead>
    );
}
