// `bun test` runs sources without Vite: transforms the Lingui macros as `@lingui/vite-plugin` does in the build.
import { transform } from "@lingui/native-tools";
import { plugin } from "bun";

plugin({
    name: "lingui-macro",
    setup(build) {
        build.onLoad({ filter: /\/website\/src\/.*\.tsx?$/ }, async ({ path }) => {
            const source = await Bun.file(path).text();
            const loader = path.endsWith("x") ? "tsx" : "ts";
            if (!/@lingui\/(core|react)\/macro/.test(source)) return { contents: source, loader };
            const { code } = await transform(source, path, { sourceMaps: "inline" });
            return { contents: code, loader: "jsx" };
        });
    },
});
