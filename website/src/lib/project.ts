// Build time only: reads the repo checkout.
import { readFileSync } from "node:fs";
import path from "node:path";

/** The repo root; scripts run in `website/`. */
export const repoRoot = path.resolve(process.cwd(), "..");

/** `MARKETING_VERSION` of project.yml, the same source as scripts/release.sh. */
export function readVersion(): string {
    const yml = readFileSync(path.join(repoRoot, "project.yml"), "utf8");
    const match = /^\s*MARKETING_VERSION:\s*["']?([\d.]+)["']?\s*$/m.exec(yml);
    if (!match?.[1]) throw new Error("project.yml has no MARKETING_VERSION");
    return match[1];
}
