/// <reference types="vite/client" />

// Replaced by Vite `define`, from project.yml.
declare const __FLOW_VERSION__: string;

declare module "virtual:locale-chunks" {
    /** Locale → client chunk URL of its catalog (`lib/vite-chunks.ts`). */
    const chunks: Record<string, string>;
    export default chunks;
}

declare module "*.po" {
    import type { Messages } from "@lingui/core";

    export const messages: Messages;
}

declare module "virtual:doc-chunks" {
    /** Doc path relative to `docs/` → client chunk URL (`lib/vite-docs.ts`). */
    const chunks: Record<string, string>;
    export default chunks;
}
