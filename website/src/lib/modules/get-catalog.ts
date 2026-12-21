import { createServerFn } from "@tanstack/react-start";
import { staticFunctionMiddleware } from "@tanstack/start-static-server-functions";

import type { Catalog } from "./catalog";

/** The modules of `/modules`. */
export const getCatalog = createServerFn({ method: "GET" })
    .middleware([staticFunctionMiddleware])
    .handler(async (): Promise<Catalog> => {
        const { loadCatalog } = await import("./load");
        return loadCatalog();
    });
