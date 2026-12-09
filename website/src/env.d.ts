/// <reference types="vite/client" />

// Replaced by Vite `define`, from project.yml.
declare const __FLOW_VERSION__: string;

declare module "virtual:doc-chunks" {
    /** Doc path relative to `docs/` → client chunk URL (`lib/vite-docs.ts`). */
    const chunks: Record<string, string>;
    export default chunks;
}
