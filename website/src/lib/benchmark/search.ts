// Search params of `/benchmark`.
import * as v from "valibot";

import { targets } from "./schema";

export const searchDefaults = { target: "Playback", q: "", constant: false, dirty: true } as const;

export const searchSchema = v.object({
    baseline: v.optional(v.string()),
    target: v.optional(v.fallback(v.picklist(targets), searchDefaults.target), searchDefaults.target),
    q: v.optional(v.fallback(v.string(), searchDefaults.q), searchDefaults.q),
    /** Show series whose values never change. */
    constant: v.optional(v.fallback(v.boolean(), searchDefaults.constant), searchDefaults.constant),
    /** Show runs from a dirty working tree. */
    dirty: v.optional(v.fallback(v.boolean(), searchDefaults.dirty), searchDefaults.dirty),
});
