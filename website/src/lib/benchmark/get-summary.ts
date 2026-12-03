import { createServerFn } from "@tanstack/react-start";
import { staticFunctionMiddleware } from "@tanstack/start-static-server-functions";

import type { MachineSummary } from "./summary";

/** The machines of `/benchmark`. */
export const getSummary = createServerFn({ method: "GET" })
    .middleware([staticFunctionMiddleware])
    .handler(async (): Promise<MachineSummary[]> => {
        const [{ loadBenchmark }, { summarize }] = await Promise.all([import("./load"), import("./summary")]);
        const { histories, launch, thresholds } = loadBenchmark();
        return summarize(histories, thresholds, launch);
    });
