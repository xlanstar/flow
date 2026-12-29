// Build-time only (vite.config.ts): tells prerender the client chunk of a lazily loaded module, for a modulepreload.
import type { Plugin } from "vite";

/**
 * The module `virtualId` maps keys to client chunk URLs. `keyOf` gives the key of a dynamically imported module by its
 * id, or `undefined`. Empty in the client and in dev; TanStack Start builds the client before the server.
 */
export function chunkUrls(virtualId: string, keyOf: (id: string) => string | undefined): Plugin {
    const resolvedId = `\0${virtualId}`;
    let chunks: Record<string, string> = {};
    return {
        name: `flow:chunks:${virtualId}`,
        buildStart() {
            if (this.environment.config.consumer === "client") chunks = {};
        },
        resolveId: (id) => (id === virtualId ? resolvedId : undefined),
        load(id) {
            if (id !== resolvedId) return;
            const value = this.environment.config.consumer === "server" ? chunks : {};
            return `export default ${JSON.stringify(value)};`;
        },
        generateBundle(_options, bundle) {
            if (this.environment.config.consumer !== "client") return;
            for (const chunk of Object.values(bundle)) {
                const id = chunk.type === "chunk" ? chunk.facadeModuleId : null;
                const key = id ? keyOf(id) : undefined;
                if (key !== undefined) chunks[key] = `/${chunk.fileName}`;
            }
        },
    };
}
