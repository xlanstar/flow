import { describe, expect, test } from "bun:test";

import { createStringifier } from "fumadocs-core/mdx-plugins/stringifier";
import type { Root } from "mdast";
import type { MdxJsxFlowElement } from "mdast-util-mdx-jsx";
import { remark } from "remark";
import remarkGfm from "remark-gfm";
import { VFile } from "vfile";

import type { ChartData } from "../chart/spec";
import { remarkChart } from "./remark-chart";

function run(markdown: string) {
    const file = new VFile({ path: "PAGE.md", value: markdown });
    const processor = remark().use(remarkGfm).use(remarkChart);
    const tree = processor.runSync(processor.parse(file), file) as Root;
    return { tree, markdown: createStringifier(file).stringify(tree) };
}

const table = "| 指標 | Flow | mpv |\n| --- | ---: | ---: |\n| CPU | 9% | 18% |\n";

describe("remarkChart", () => {
    test("wraps the table in a Chart and keeps only the table in the Markdown", () => {
        const { tree, markdown } = run(`Intro\n\n<!-- chart bar ref=Flow -->\n${table}\nAfter\n`);
        expect(tree.children.map((node) => node.type)).toEqual(["paragraph", "mdxJsxFlowElement", "paragraph"]);
        const chart = tree.children[1] as MdxJsxFlowElement;
        expect(chart.name).toBe("Chart");
        expect(chart.children.map((node) => node.type)).toEqual(["table"]);
        const data = JSON.parse(chart.attributes[0]!.value as string) as ChartData;
        expect(data.spec).toEqual({ type: "bar", scale: "shared", ref: "Flow" });
        expect(data.table.rows[0]!.cells.map((cell) => cell?.value)).toEqual([9, 18]);
        expect(markdown).not.toContain("<!--");
        expect(markdown).toContain("| CPU | 9% | 18% |");
    });

    test("leaves other comments", () => {
        const { tree } = run(`<!-- note -->\n\n${table}`);
        expect(tree.children.map((node) => node.type)).toEqual(["html", "table"]);
    });

    test.each([
        ["no table", "<!-- chart bar -->\n\ntext\n", /must be right above a table/],
        ["a bad cell", "<!-- chart bar -->\n| a | b |\n| - | - |\n| x | fast |\n", /"fast" is not a number/],
    ])("fails on %s", (_name, markdown, error) => {
        expect(() => run(markdown)).toThrow(error);
    });
});
