// Build time only.
import { statSync } from "node:fs";
import path from "node:path";

/**
 * A cache of one value computed from `files` in `dir`, kept until any of them changes: prerendering reads them once
 * for every route, while `vite dev` still sees edits.
 */
export function fileMemo<T>(): (dir: string, files: readonly string[], compute: () => T) => T {
    let cached: { key: string; value: T } | undefined;
    return (dir, files, compute) => {
        const stamps = files.map((file) => {
            const stat = statSync(path.join(dir, file));
            return `${file}:${stat.mtimeMs}:${stat.size}`;
        });
        const key = [dir, ...stamps].join("\n");
        if (cached?.key !== key) cached = { key, value: compute() };
        return cached.value;
    };
}
