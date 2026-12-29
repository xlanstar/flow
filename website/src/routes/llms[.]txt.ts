import { createFileRoute } from "@tanstack/react-router";

import { textResponse } from "@/lib/http";
import { englishTagline, siteUrl } from "@/lib/site";
import { benchmarkMarkdownUrl, llmsFullUrl, modulesMarkdownUrl } from "@/lib/urls";

export const Route = createFileRoute("/llms.txt")({
    server: {
        handlers: {
            GET: async () => {
                const { llmsSections } = await import("@/lib/source");
                const body = [
                    "# Flow",
                    "",
                    `> ${englishTagline}: a playback engine, a GPU image processing pipeline, and modules behind stable interfaces.`,
                    "",
                    `Every page has a Markdown version: add \`.md\` to its URL, or request it with \`Accept: text/markdown\`. All docs in one file: ${siteUrl}${llmsFullUrl}.`,
                ];
                for (const section of await llmsSections()) body.push("", `## ${section.title}`, "", section.list);
                body.push(
                    "",
                    "## Benchmark",
                    "",
                    `- [Benchmark](${siteUrl}${benchmarkMarkdownUrl}): the latest baseline of each machine and its change from the previous one`,
                    "",
                    "## Community Modules",
                    "",
                    `- [Community Modules](${siteUrl}${modulesMarkdownUrl}): modules by the community, with version, license, download, and SHA-256`,
                );
                return textResponse(`${body.join("\n")}\n`);
            },
        },
    },
});
