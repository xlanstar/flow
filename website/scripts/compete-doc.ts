// Rewrites the generated part of docs/compete.md from Benchmarks/History/Compete/; run in website/.
import { readFileSync, writeFileSync } from "node:fs";

import { competeDocPath, competeSection, replaceCompeteSection } from "../src/lib/benchmark/compete-doc.ts";
import { loadCompete } from "../src/lib/benchmark/load.ts";

const doc = readFileSync(competeDocPath, "utf8");
const updated = replaceCompeteSection(doc, competeSection(loadCompete()));
if (updated !== doc) writeFileSync(competeDocPath, updated);
