import { createFileRoute } from "@tanstack/react-router";

import { textResponse } from "@/lib/http";
import { siteUrl, tagline } from "@/lib/site";
import { benchmarkMarkdownUrl, llmsFullUrl, modulesMarkdownUrl } from "@/lib/urls";

export const Route = createFileRoute("/llms.txt")({
    server: {
        handlers: {
            GET: async () => {
                const { llmsSections } = await import("@/lib/source");
                const body = [
                    "# Flow",
                    "",
                    `> ${tagline}。結合播放引擎、GPU 影像處理框架、AI 影像增強，以及介面與實作分離的模組架構。`,
                    "",
                    `每頁都有 Markdown 版本：網址加上 \`.md\`，或以 \`Accept: text/markdown\` 請求。全部文件串接於 ${siteUrl}${llmsFullUrl}。`,
                ];
                for (const section of await llmsSections()) body.push("", `## ${section.title}`, "", section.list);
                body.push(
                    "",
                    "## Benchmark",
                    "",
                    `- [Benchmark](${siteUrl}${benchmarkMarkdownUrl}): 各機器最新一次 baseline 的結果與相對前一次的變化`,
                    "",
                    "## Community Modules",
                    "",
                    `- [Community Modules](${siteUrl}${modulesMarkdownUrl}): 社群開發的模組，含版本、授權、下載與 SHA-256`,
                );
                return textResponse(`${body.join("\n")}\n`);
            },
        },
    },
});
