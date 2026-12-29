import { defineConfig } from "@lingui/cli";
import { formatter } from "@lingui/format-po";
import { createSwcExtractor } from "@lingui/native-tools";

import { defaultLocale, locales } from "./src/lib/locale.ts";

// `bun run extract` updates the catalogs; `bun run build` fails on a missing translation.
export default defineConfig({
    sourceLocale: defaultLocale,
    locales: [...locales],
    catalogs: [{ path: "<rootDir>/src/locales/{locale}", include: ["src"], exclude: ["**/*.test.*"] }],
    // Without line numbers, moving code does not change the catalogs.
    format: formatter({ lineNumbers: false }),
    extractors: [createSwcExtractor()],
});
