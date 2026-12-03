// Build time only: runs inside fumadocs-mdx (DESIGN.md §4.7).
import { replaceSource } from "fumadocs-core/mdx-plugins/stringifier";
import type { Root, Table } from "mdast";
import type { MdxJsxFlowElement } from "mdast-util-mdx-jsx";
import { toString } from "mdast-util-to-string";
import type { Transformer } from "unified";
import { SKIP, visit } from "unist-util-visit";

import { chartData, parseChartComment } from "../chart/spec.ts";

/**
 * `<!-- chart … -->` and the table after it become `<Chart data="…">` wrapping the table, so the HTML shows a chart
 * and keeps the table. The Markdown output keeps only the table.
 */
export function remarkChart(): Transformer<Root, Root> {
    return (tree, file) => {
        visit(tree, "html", (node, index, parent) => {
            const comment = parseChartComment(node.value);
            if (!comment || !parent || index === undefined) return;
            const table = parent.children[index + 1];
            if (table?.type !== "table") return file.fail("`<!-- chart -->` must be right above a table", node);
            let data: ReturnType<typeof chartData>;
            try {
                data = chartData(comment, cellTexts(table));
            } catch (error) {
                return file.fail(error instanceof Error ? error.message : String(error), table);
            }
            const chart: MdxJsxFlowElement = {
                type: "mdxJsxFlowElement",
                name: "Chart",
                attributes: [{ type: "mdxJsxAttribute", name: "data", value: JSON.stringify(data) }],
                children: [table],
            };
            replaceSource(file, node, "");
            parent.children.splice(index, 2, chart);
            return [SKIP, index + 1];
        });
    };
}

function cellTexts(table: Table): string[][] {
    return table.children.map((row) => row.children.map((cell) => toString(cell)));
}
