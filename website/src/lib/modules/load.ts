// Build time only: reads community/ of the checkout.
import { readFileSync } from "node:fs";
import path from "node:path";

import { fileMemo } from "../file-memo.ts";
import { repoRoot } from "../project.ts";
import { type Catalog, parseCatalog } from "./catalog.ts";

const communityDir = path.join(repoRoot, "community");
const catalogFile = "modules.json";
const memo = fileMemo<Catalog>();

/** community/modules.json, checked; the build fails if it does not check out. */
export function loadCatalog(): Catalog {
    return memo(communityDir, [catalogFile], () =>
        parseCatalog(readFileSync(path.join(communityDir, catalogFile), "utf8"), `community/${catalogFile}`),
    );
}
